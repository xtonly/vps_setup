#!/usr/bin/env bash
set -uo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"

# ======================================================================
# VPS 综合管理与安全运维工具 (v7.3.1 生产加固版)
# 适用系统: Debian / Ubuntu (仅支持 dpkg/apt 系列)
# 生产级特性:
#   - 严禁启动即自动 apt upgrade；所有基线变更均按需显式确认
#   - 统一单键 Y 确认与关键操作二次拦截；全流程审计日志 + flock 互斥锁
#   - 0-fork 纯 Bash 响应式 UI 引擎 + 并发网络探测 + 10分钟缓存秒开
#   - UFW 移除 before.rules 无条件放行绕过，启用前扫描端口并校验 CIDR 防自锁
#   - SSH 改端口增加 sshd -T + 多栈真实 TCP Banner 握手校验 + 手动确认后再关旧端口
#   - 内核管理支持同版本默认跳过、强制保留 >= 2 个内核 (当前+备用)
#   - Docker 移除 eval/runlike 危险重建、移除默认 --volumes 清理、Watchtower 默认 label-enable
#   - Speedtest 移除篡改全局 /etc/resolv.conf 与禁用 TLS 校验脚本
#   - 综合测试集成三网回程 (NetQuality/backtrace/NextTrace -T)、TcpQuality、3s 倒计时与 jq 降噪
#   - 全局 atomic_replace_file 权限保护 + 按需自动依赖补齐
# ======================================================================

export DEBIAN_FRONTEND=noninteractive
APT_OPTS=(-o DPkg::Lock::Timeout=120 -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold")

# ================== 颜色代码 ==================
RED='\033[1;31m'
GREEN='\033[1;32m'
YELLOW='\033[1;33m'
BLUE='\033[1;34m'
MAGENTA='\033[1;35m'
CYAN='\033[1;36m'
WHITE='\033[1;37m'
RESET='\033[0m'

# ================== 自适应 UI 排版引擎 (0-fork 纯 Bash) ==================
UI_MAX_WIDTH=72
UI_MIN_WIDTH=36
UI_TERM_W=72
UI_W=0

UI_UTF8_LOCALE="C.UTF-8"
if command -v locale >/dev/null 2>&1; then
    _detected_utf8=$(locale -a 2>/dev/null | grep -iE '^(C|en_US)\.utf-?8$' | head -n 1 || true)
    [[ -n "$_detected_utf8" ]] && UI_UTF8_LOCALE="$_detected_utf8"
    unset _detected_utf8
fi

ui_refresh_term_width() {
    local cols=""
    if command -v tput >/dev/null 2>&1; then
        cols=$(tput cols 2>/dev/null || true)
    fi
    if [[ -z "$cols" || ! "$cols" =~ ^[0-9]+$ ]] && command -v stty >/dev/null 2>&1; then
        cols=$(stty size 2>/dev/null | awk '{print $2}' || true)
    fi
    if [[ -z "$cols" || ! "$cols" =~ ^[0-9]+$ ]]; then
        cols="${COLUMNS:-$UI_MAX_WIDTH}"
    fi
    [[ "$cols" =~ ^[0-9]+$ ]] || cols="$UI_MAX_WIDTH"
    (( cols < UI_MIN_WIDTH )) && cols="$UI_MIN_WIDTH"
    (( cols > UI_MAX_WIDTH )) && cols="$UI_MAX_WIDTH"
    UI_TERM_W="$cols"
}

ui_term_width() {
    echo "$UI_TERM_W"
}

ui_calc_width() {
    local text="${1:-}"
    local old_lc="${LC_ALL:-}"
    local chars bytes
    LC_ALL="$UI_UTF8_LOCALE"
    chars=${#text}
    LC_ALL=C
    bytes=${#text}
    if [[ -n "$old_lc" ]]; then
        LC_ALL="$old_lc"
    else
        unset LC_ALL 2>/dev/null || true
    fi
    if (( bytes > chars )); then
        UI_W=$(( chars + (bytes - chars) / 2 ))
    else
        UI_W="$chars"
    fi
}

ui_display_width() {
    ui_calc_width "${1:-}"
    echo "$UI_W"
}

ui_line() {
    local ch="${1:-=}"
    local width="${2:-$UI_TERM_W}"
    (( width > UI_TERM_W )) && width="$UI_TERM_W"
    local line=""
    printf -v line '%*s' "$width" ''
    line=${line// /$ch}
    echo -e "${MAGENTA}${line}${RESET}"
}

ui_header() {
    local title="${1:-}"
    local width="${2:-$UI_TERM_W}"
    (( width > UI_TERM_W )) && width="$UI_TERM_W"
    ui_calc_width "$title"
    local tw="$UI_W" pad left right l_str="" r_str=""
    if (( tw + 6 > width )); then
        ui_line "=" "$width"
        if (( width > tw )); then
            left=$(( (width - tw) / 2 ))
            printf -v l_str '%*s' "$left" ''
        fi
        echo -e "${CYAN}${l_str}${title}${RESET}"
        ui_line "=" "$width"
        return 0
    fi
    pad=$((width - tw - 2))
    left=$((pad / 2))
    right=$((pad - left))
    printf -v l_str '%*s' "$left" ''
    printf -v r_str '%*s' "$right" ''
    l_str=${l_str// /=}
    r_str=${r_str// /=}
    echo -e "${MAGENTA}${l_str}${CYAN} ${title} ${MAGENTA}${r_str}${RESET}"
}

ui_banner() {
    local title="${1:-}"
    local width="${2:-$UI_TERM_W}"
    (( width > UI_TERM_W )) && width="$UI_TERM_W"
    ui_calc_width "$title"
    local tw="$UI_W" pad left l_str=""
    if (( width > tw )); then
        pad=$((width - tw))
        left=$((pad / 2))
        printf -v l_str '%*s' "$left" ''
    fi
    ui_line "=" "$width"
    echo -e "${CYAN}${l_str}${title}${RESET}"
    ui_line "=" "$width"
}

ui_clear() {
    printf '\033[H\033[2J'
}

UI_FRAME=""

ui_frame_begin() {
    UI_FRAME='\033[H\033[2J'
}

ui_frame_add() {
    UI_FRAME+="${1:-}\n"
}

ui_frame_line() {
    local ch="${1:-=}"
    local width="${2:-$UI_TERM_W}"
    (( width > UI_TERM_W )) && width="$UI_TERM_W"
    local line=""
    printf -v line '%*s' "$width" ''
    line=${line// /$ch}
    UI_FRAME+="${MAGENTA}${line}${RESET}\n"
}

ui_frame_header() {
    local title="${1:-}"
    local width="${2:-$UI_TERM_W}"
    (( width > UI_TERM_W )) && width="$UI_TERM_W"
    ui_calc_width "$title"
    local tw="$UI_W" pad left right l_str="" r_str=""
    if (( tw + 6 > width )); then
        ui_frame_line "=" "$width"
        if (( width > tw )); then
            left=$(( (width - tw) / 2 ))
            printf -v l_str '%*s' "$left" ''
        fi
        UI_FRAME+="${CYAN}${l_str}${title}${RESET}\n"
        ui_frame_line "=" "$width"
        return 0
    fi
    pad=$((width - tw - 2))
    left=$((pad / 2))
    right=$((pad - left))
    printf -v l_str '%*s' "$left" ''
    printf -v r_str '%*s' "$right" ''
    l_str=${l_str// /=}
    r_str=${r_str// /=}
    UI_FRAME+="${MAGENTA}${l_str}${CYAN} ${title} ${MAGENTA}${r_str}${RESET}\n"
}

ui_frame_banner() {
    local title="${1:-}"
    local width="${2:-$UI_TERM_W}"
    (( width > UI_TERM_W )) && width="$UI_TERM_W"
    ui_calc_width "$title"
    local tw="$UI_W" pad left l_str=""
    if (( width > tw )); then
        pad=$((width - tw))
        left=$((pad / 2))
        printf -v l_str '%*s' "$left" ''
    fi
    ui_frame_line "=" "$width"
    UI_FRAME+="${CYAN}${l_str}${title}${RESET}\n"
    ui_frame_line "=" "$width"
}

ui_frame_flush() {
    printf '%b' "$UI_FRAME"
    UI_FRAME=""
}

# ================== 全局路径与状态 ==================
SCRIPT_TITLE="VPS 综合管理与安全运维工具 (v7.3.1 生产加固版)"
if [[ -f "${BASH_SOURCE[0]:-}" && -r "${BASH_SOURCE[0]:-}" ]]; then
    _parsed_title=$(head -n 20 "${BASH_SOURCE[0]}" 2>/dev/null | awk '
        /^#[[:space:]]*={10,}/ { found = 1; next }
        found && /^#[[:space:]]*[^=[:space:]]/ {
            sub(/^#[[:space:]]*/, "")
            sub(/[[:space:]]*$/, "")
            print
            exit
        }
    ' || true)
    [[ -n "$_parsed_title" ]] && SCRIPT_TITLE="$_parsed_title"
    unset _parsed_title
fi
SCRIPT_VERSION=$(printf '%s' "$SCRIPT_TITLE" | grep -oE 'v?[0-9]+(\.[0-9]+)+' | head -n 1 || echo "7.3.1")
LOCK_FILE="/var/lock/vps-manager.lock"
LOG_FILE="/var/log/vps-manager.log"
NET_CACHE_FILE="/run/vps-manager-net.cache"
NET_CACHE_TTL=600
TARGET_KERNEL_STATE="/root/.vps_target_kernel"

CADDYFILE="/etc/caddy/Caddyfile"
BACKUP_CADDYFILE="${CADDYFILE}.bak"
PROXY_CONFIG_FILE="/root/caddy_reverse_proxies.txt"

SHOES_CONF_FILE="/etc/shoes/config.yaml"
SHOES_ENV_FILE="/etc/shoes/.env"

OFFLINE_MODE=0
if [[ "${1:-}" == "--offline" ]]; then
    OFFLINE_MODE=1
fi

# 权限校验
if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo -e "${RED}错误：请使用 root 用户运行此脚本${RESET}"
    exit 1
fi

# 严格 OS 预检 (仅支持 Debian / Ubuntu)
if [[ -f /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    OS_ID="${ID:-}"
    OS_CODENAME="${VERSION_CODENAME:-}"
    OS_VER="${VERSION_ID:-}"
    SYS_PRETTY_NAME="${PRETTY_NAME:-Unknown Linux}"
else
    echo -e "${RED}错误：无法读取 /etc/os-release，此脚本仅支持 Debian / Ubuntu。${RESET}"
    exit 1
fi

if [[ "$OS_ID" != "debian" && "$OS_ID" != "ubuntu" ]]; then
    echo -e "${RED}错误：检测到当前系统为 ${SYS_PRETTY_NAME} (${OS_ID})，本脚本仅支持 Debian / Ubuntu！${RESET}"
    exit 1
fi

# ================== 全局并发锁与审计日志 ==================
acquire_lock() {
    if command -v flock >/dev/null 2>&1; then
        mkdir -p "$(dirname "$LOCK_FILE")"
        exec 200>"$LOCK_FILE"
        if ! flock -n 200; then
            echo -e "${RED}错误：另一个 vps-manager 实例正在运行 (${LOCK_FILE})，为防并发修改系统配置冲突，已退出。${RESET}"
            exit 1
        fi
    fi
}

audit_log() {
    local action="${1:-unknown}"
    local detail="${2:-}"
    local ts actor
    ts=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "unknown-time")
    actor="${SUDO_USER:-root}"
    mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
    touch "$LOG_FILE" 2>/dev/null && chmod 600 "$LOG_FILE" 2>/dev/null || true
    printf '[%s] [actor=%s] [%s] %s\n' "$ts" "$actor" "$action" "$detail" >> "$LOG_FILE" 2>/dev/null || true
}

# ================== 通用交互与校验函数 ==================
pause_return() {
    echo ""
    read -n 1 -s -r -p "按任意键返回..."
    echo ""
}

confirm_action() {
    local prompt="${1:-确认执行此操作吗？}"
    local ans=""
    IFS= read -n 1 -r -p "${prompt} [按 Y 确认，其他任意键返回]: " ans
    [[ -n "$ans" ]] && echo ""
    [[ "$ans" =~ ^[Yy]$ ]]
}

confirm_danger() {
    local warning="${1:-高危操作！}"
    local ans=""
    echo -e "${RED}${warning}${RESET}"
    IFS= read -n 1 -r -p "请按 Y 确认执行，按其他任意键返回: " ans
    [[ -n "$ans" ]] && echo ""
    [[ "$ans" =~ ^[Yy]$ ]]
}

is_valid_port() {
    local p="${1:-}"
    [[ "$p" =~ ^[1-9][0-9]{0,4}$ ]] && (( p >= 1 && p <= 65535 ))
}

is_valid_ipv4() {
    local ip="${1:-}"
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local IFS='.'
    local -a octets
    read -r -a octets <<< "$ip"
    [[ ${#octets[@]} -eq 4 ]] || return 1
    local o
    for o in "${octets[@]}"; do
        [[ "$o" =~ ^(0|[1-9][0-9]{0,2})$ ]] || return 1
        (( o >= 0 && o <= 255 )) || return 1
    done
    return 0
}

# 原子替换目标文件并保留原文件权限与属主
atomic_replace_file() {
    local tmp_file="$1"
    local target_file="$2"
    local default_mode="${3:-644}"
    if [[ -e "$target_file" ]]; then
        chmod --reference="$target_file" "$tmp_file" 2>/dev/null || chmod "$default_mode" "$tmp_file" 2>/dev/null || true
        chown --reference="$target_file" "$tmp_file" 2>/dev/null || true
    else
        chmod "$default_mode" "$tmp_file" 2>/dev/null || true
    fi
    if ! mv -f "$tmp_file" "$target_file"; then
        rm -f "$tmp_file"
        return 1
    fi
    return 0
}

is_valid_ip() {
    local ip="${1:-}"
    [[ -z "$ip" ]] && return 1
    # IPv4 零开销纯 Bash 快路径
    is_valid_ipv4 "$ip" && return 0
    [[ "$ip" == *:* ]] || return 1
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import ipaddress, sys; ipaddress.ip_address(sys.argv[1])' "$ip" 2>/dev/null
        return $?
    fi
    if [[ "$ip" =~ ^::ffff:([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        is_valid_ipv4 "${ip#::ffff:}" && return 0
    fi
    [[ "$ip" != *:::* && "$ip" =~ ^[0-9a-fA-F:]+$ ]] && return 0
    return 1
}

is_valid_cidr() {
    local cidr="${1:-}"
    [[ -z "$cidr" ]] && return 1
    if [[ "$cidr" != */* ]]; then
        is_valid_ip "$cidr"
        return $?
    fi
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import ipaddress, sys; ipaddress.ip_network(sys.argv[1], strict=False)' "$cidr" 2>/dev/null
        return $?
    fi
    local addr="${cidr%/*}"
    local prefix="${cidr#*/}"
    [[ "$prefix" =~ ^[0-9]{1,3}$ ]] || return 1
    if is_valid_ipv4 "$addr"; then
        (( prefix >= 0 && prefix <= 32 ))
        return $?
    fi
    is_valid_ip "$addr" && (( prefix >= 0 && prefix <= 128 ))
}

is_valid_ipv6_cidr() {
    local cidr="${1:-}"
    [[ -z "$cidr" ]] && return 1
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import ipaddress, sys; n = ipaddress.ip_network(sys.argv[1], strict=False); assert n.version == 6' "$cidr" 2>/dev/null
        return $?
    fi
    [[ "$cidr" =~ ^([0-9a-fA-F:]+)/([0-9]{1,3})$ ]] || return 1
    local addr="${BASH_REMATCH[1]}"
    local prefix="${BASH_REMATCH[2]}"
    (( prefix >= 1 && prefix <= 128 )) || return 1
    is_valid_ip "$addr"
}

is_valid_domain() {
    local d="${1:-}"
    [[ -n "$d" && ${#d} -le 253 ]] || return 1
    [[ "$d" =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}$ || "$d" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]]
}

detect_virt_type() {
    if command -v systemd-detect-virt >/dev/null 2>&1; then
        systemd-detect-virt 2>/dev/null || echo "unknown"
    elif [[ -f /proc/1/environ ]] && tr '\0' '\n' < /proc/1/environ 2>/dev/null | grep -q 'container='; then
        echo "container"
    else
        echo "unknown"
    fi
}

is_container_env() {
    local v="${VIRT_TYPE:-}"
    [[ -z "$v" ]] && v=$(detect_virt_type)
    [[ "$v" == "lxc" || "$v" == "lxc-libvirt" || "$v" == "openvz" || "$v" == "docker" || "$v" == "podman" || "$v" == "systemd-nspawn" || "$v" == "container" ]]
}

get_github_latest_tag() {
    local repo="${1:-}"
    local tag=""
    tag=$(curl -sL -A "Mozilla/5.0" --connect-timeout 5 --max-time 8 "https://api.github.com/repos/${repo}/releases/latest" 2>/dev/null \
        | grep '"tag_name":' | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/')
    if [[ -z "$tag" || "$tag" == "null" ]]; then
        tag=$(curl -sIL -A "Mozilla/5.0" --connect-timeout 5 --max-time 8 -o /dev/null -w '%{url_effective}' "https://github.com/${repo}/releases/latest" 2>/dev/null \
            | awk -F'/tag/' '{print $2}' | cut -d'?' -f1 | tr -d '\r\n[:space:]')
    fi
    echo "$tag"
}

# 按需检查并自动安装缺失命令对应的系统软件包 ("cmd:pkg" ...)
ensure_pkg_deps() {
    local -a missing_pkgs=()
    local item cmd pkg existing
    for item in "$@"; do
        cmd="${item%%:*}"
        pkg="${item#*:}"
        if ! command -v "$cmd" >/dev/null 2>&1; then
            local dup=0
            for existing in "${missing_pkgs[@]+"${missing_pkgs[@]}"}"; do
                if [[ "$existing" == "$pkg" ]]; then
                    dup=1
                    break
                fi
            done
            [[ "$dup" -eq 0 ]] && missing_pkgs+=("$pkg")
        fi
    done
    [[ ${#missing_pkgs[@]} -eq 0 ]] && return 0

    echo -e "${YELLOW}--> 检测到缺少必要环境组件 (${missing_pkgs[*]})，正在自动安装...${RESET}"
    if apt-get update -y >/dev/null 2>&1 && apt-get "${APT_OPTS[@]}" install -y "${missing_pkgs[@]}"; then
        audit_log "AUTO_INSTALL_DEPS" "pkgs=${missing_pkgs[*]}"
        echo -e "${GREEN}依赖环境 (${missing_pkgs[*]}) 已自动安装就绪！${RESET}"
        return 0
    fi
    echo -e "${RED}依赖组件 (${missing_pkgs[*]}) 自动安装失败，请检查软件源或网络！${RESET}"
    return 1
}

# 安全追加公钥到 authorized_keys (支持指定用户并自动修正属主权限)
append_authorized_key() {
    local auth_file="$1"
    local pubkey="$2"
    local owner_user="${3:-root}"
    local ssh_dir
    ssh_dir=$(dirname "$auth_file")
    mkdir -p "$ssh_dir" && chmod 700 "$ssh_dir"
    touch "$auth_file" && chmod 600 "$auth_file"
    if [[ -s "$auth_file" ]] && [[ "$(tail -c 1 "$auth_file" | wc -l)" -eq 0 ]]; then
        echo "" >> "$auth_file"
    fi
    printf '%s\n' "$pubkey" >> "$auth_file"
    if id "$owner_user" >/dev/null 2>&1; then
        local owner_grp
        owner_grp=$(id -gn "$owner_user" 2>/dev/null || echo "$owner_user")
        chown -R "${owner_user}:${owner_grp}" "$ssh_dir" 2>/dev/null || true
    fi
}

# 检测系统是否启用了 Ubuntu 22.10+/24.04+ 的 ssh.socket 激活模式
is_ssh_socket_used() {
    systemctl is-enabled --quiet ssh.socket 2>/dev/null || systemctl is-active --quiet ssh.socket 2>/dev/null
}

apply_ssh_socket_port() {
    local port="$1"
    if is_ssh_socket_used; then
        mkdir -p /etc/systemd/system/ssh.socket.d
        cat > /etc/systemd/system/ssh.socket.d/override.conf <<EOF
[Socket]
ListenStream=
ListenStream=${port}
EOF
    fi
}

restart_ssh_service() {
    sshd -t >/dev/null 2>&1 || return 1
    if is_ssh_socket_used; then
        systemctl daemon-reload >/dev/null 2>&1
        systemctl stop ssh.service >/dev/null 2>&1 || true
        systemctl restart ssh.socket >/dev/null 2>&1 || return 1
        return 0
    fi
    systemctl restart sshd >/dev/null 2>&1 || systemctl restart ssh >/dev/null 2>&1
}

invalidate_net_cache() {
    rm -f "$NET_CACHE_FILE" 2>/dev/null || true
}

refresh_kernel_display() {
    KERNEL_VER=$(uname -r)
    TCP_CONG=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "unknown")
    TCP_QDISC=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo "unknown")
    if [[ "$TCP_CONG" == "bbr" && "$TCP_QDISC" == "fq" ]]; then
        KERNEL_EXTRA=" [BBR+FQ]"
    else
        KERNEL_EXTRA=""
    fi
    KERNEL_DISPLAY="${KERNEL_VER}${KERNEL_EXTRA}"
}

# ================== 网络探针与硬件看板 (零静默安装/快速降级) ==================
fetch_v4() {
    if [[ "$OFFLINE_MODE" -eq 1 ]] || ! command -v curl >/dev/null 2>&1; then
        echo "未探测"
        return 0
    fi
    local ip url
    for url in "https://api-ipv4.ip.sb/ip" "https://api.ipify.org" "https://ipv4.icanhazip.com"; do
        ip=$(curl -s4fL -A "Mozilla/5.0" --connect-timeout 1 --max-time 2 "$url" 2>/dev/null | tr -d '\r\n[:space:]')
        if is_valid_ipv4 "$ip"; then
            echo "$ip"
            return 0
        fi
    done
    echo "无法获取"
}

fetch_v6() {
    if [[ ! -d /proc/sys/net/ipv6 ]] || [[ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 0)" == "1" ]]; then
        echo "已禁用"
        return 0
    fi
    ip -6 addr show scope global 2>/dev/null | grep -q "inet6" || { echo "无 IPv6"; return 0; }
    if [[ "$OFFLINE_MODE" -eq 1 ]] || ! command -v curl >/dev/null 2>&1; then
        echo "未探测"
        return 0
    fi
    local ip url
    for url in "https://api-ipv6.ip.sb/ip" "https://v6.ident.me" "https://ipv6.icanhazip.com"; do
        ip=$(curl -s6fL -A "Mozilla/5.0" --connect-timeout 1 --max-time 2 "$url" 2>/dev/null | tr -d '\r\n[:space:]')
        if [[ "$ip" == *:* ]] && is_valid_ip "$ip"; then
            echo "$ip"
            return 0
        fi
    done
    echo "无 IPv6"
}

fetch_geoip_info() {
    local v4_ip="${1:-}"
    local asn="" loc=""
    if [[ "$OFFLINE_MODE" -eq 0 ]] && command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
        local target_ip=""
        local -a curl_proto=()
        if is_valid_ipv4 "$v4_ip"; then
            target_ip="$v4_ip"
            curl_proto=(-4)
        elif [[ -n "${LOCAL_IP:-}" && "${LOCAL_IP:-}" != "未分配" ]]; then
            curl_proto=(-4)
        fi

        local geo_ipsb=""
        if [[ -n "$target_ip" ]]; then
            geo_ipsb=$(curl -sfL "${curl_proto[@]+"${curl_proto[@]}"}" -A "Mozilla/5.0" --connect-timeout 1 --max-time 2 "https://api.ip.sb/geoip/${target_ip}" 2>/dev/null || true)
        else
            geo_ipsb=$(curl -sfL "${curl_proto[@]+"${curl_proto[@]}"}" -A "Mozilla/5.0" --connect-timeout 1 --max-time 2 "https://api.ip.sb/geoip" 2>/dev/null || true)
        fi

        if [[ -n "$geo_ipsb" ]] && echo "$geo_ipsb" | jq -e '.asn' >/dev/null 2>&1; then
            local asn_num asn_org country city
            asn_num=$(echo "$geo_ipsb" | jq -r '.asn // empty')
            asn_org=$(echo "$geo_ipsb" | jq -r '.asn_organization // empty')
            country=$(echo "$geo_ipsb" | jq -r '.country // empty')
            city=$(echo "$geo_ipsb" | jq -r '.city // empty')
            [[ -n "$asn_num" ]] && asn="AS${asn_num}${asn_org:+ ${asn_org}}"
            [[ -n "$country" ]] && loc="${country}${city:+ / $city}"
        fi

        if [[ -z "$asn" ]]; then
            local info_path="${target_ip:+${target_ip}/}"
            local ipinfo_json
            ipinfo_json=$(curl -sfL "${curl_proto[@]+"${curl_proto[@]}"}" -A "Mozilla/5.0" --connect-timeout 1 --max-time 2 "https://ipinfo.io/${info_path}json" 2>/dev/null || true)
            if [[ -n "$ipinfo_json" ]] && echo "$ipinfo_json" | jq empty >/dev/null 2>&1; then
                asn=$(echo "$ipinfo_json" | jq -r '.org // empty')
                local c_code c_city
                c_code=$(echo "$ipinfo_json" | jq -r '.country // empty')
                c_city=$(echo "$ipinfo_json" | jq -r '.city // empty')
                [[ -n "$c_code" ]] && loc="${c_code}${c_city:+ / $c_city}"
            fi
        fi
    elif ! command -v curl >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
        asn="需先安装 curl/jq (菜单 1->4)"
    fi

    [[ -z "$asn" ]] && asn="Unknown ASN"
    [[ -z "$loc" || "$loc" == " / " ]] && loc="Unknown Location"
    if [[ ${#asn} -gt 52 ]]; then
        asn="${asn:0:49}..."
    fi
    printf '%s\t%s\n' "$asn" "$loc"
}

load_system_info() {
    local force_refresh="${1:-}"
    LOCAL_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | grep -oP 'src \K\S+' | head -n 1 || true)
    [[ -z "$LOCAL_IP" ]] && LOCAL_IP=$(ip -4 addr show scope global 2>/dev/null | grep -oP '(?<=inet\s)\d+(\.\d+){3}' | head -n 1 || true)
    [[ -z "$LOCAL_IP" ]] && LOCAL_IP="未分配"

    refresh_kernel_display

    CPU_CORES=$(nproc 2>/dev/null || echo "1")
    CPU_MODEL=$(awk -F: '/model name/ {name=$2} END {print name}' /proc/cpuinfo 2>/dev/null || true)
    if [[ -z "$CPU_MODEL" ]] && command -v lscpu >/dev/null 2>&1; then
        CPU_MODEL=$(LC_ALL=C lscpu 2>/dev/null | awk -F: '/Model name:/ {print $2; exit}' || true)
    fi
    CPU_MODEL=$(echo "$CPU_MODEL" | sed 's/^[ \t]*//' | sed -e 's/(R)//g' -e 's/(TM)//g' -e 's/ CPU//g' -e 's/ Processor//g' -e 's/ \+/ /g')
    [[ -z "$CPU_MODEL" ]] && CPU_MODEL="$(uname -m)"
    if [[ ${#CPU_MODEL} -gt 44 ]]; then
        CPU_MODEL="${CPU_MODEL:0:41}..."
    fi
    CPU_INFO="${CPU_CORES} Core(s) | ${CPU_MODEL}"

    # 离线模式跳过外网探测
    if [[ "$OFFLINE_MODE" -eq 1 ]]; then
        PUBLIC_IPV4="未探测"
        PUBLIC_IPV6="未探测"
        LOCAL_IP_STR="$LOCAL_IP"
        IP_ASN="离线模式"
        IP_LOC="离线模式"
        return 0
    fi

    # 命中 /run 10 分钟网络缓存则秒开
    local cache_hit=0
    if [[ "$force_refresh" != "force" && -f "$NET_CACHE_FILE" ]]; then
        local now_ts mtime_ts
        now_ts=$(date +%s 2>/dev/null || echo 0)
        mtime_ts=$(stat -c %Y "$NET_CACHE_FILE" 2>/dev/null || echo 0)
        if (( now_ts > 0 && mtime_ts > 0 && (now_ts - mtime_ts) < NET_CACHE_TTL )); then
            # shellcheck disable=SC1090
            source "$NET_CACHE_FILE" 2>/dev/null && cache_hit=1
        fi
    fi

    if [[ "$cache_hit" -eq 0 ]]; then
        echo -e "${CYAN}--> 正在并发探测公网 IP 与节点归属地 (最多等待 4 秒)...${RESET}"
        local probe_dir
        probe_dir=$(mktemp -d)
        ( fetch_v4 > "${probe_dir}/v4" ) &
        local pid_v4=$!
        ( fetch_v6 > "${probe_dir}/v6" ) &
        local pid_v6=$!
        ( fetch_geoip_info "" > "${probe_dir}/geo" ) &
        local pid_geo=$!

        # 总超时封顶 4 秒，防止残废 IPv6 或限流源拖死启动
        local wait_ticks=0
        while (( wait_ticks < 20 )); do
            if ! kill -0 "$pid_v4" 2>/dev/null && ! kill -0 "$pid_v6" 2>/dev/null && ! kill -0 "$pid_geo" 2>/dev/null; then
                break
            fi
            sleep 0.2
            wait_ticks=$((wait_ticks + 1))
        done
        kill "$pid_v4" "$pid_v6" "$pid_geo" 2>/dev/null || true
        wait "$pid_v4" "$pid_v6" "$pid_geo" 2>/dev/null || true

        PUBLIC_IPV4=$(cat "${probe_dir}/v4" 2>/dev/null || true)
        [[ -z "$PUBLIC_IPV4" ]] && PUBLIC_IPV4="无法获取"
        PUBLIC_IPV6=$(cat "${probe_dir}/v6" 2>/dev/null || true)
        [[ -z "$PUBLIC_IPV6" ]] && PUBLIC_IPV6="无 IPv6"
        local geo_line
        geo_line=$(cat "${probe_dir}/geo" 2>/dev/null || true)
        IP_ASN="${geo_line%%	*}"
        IP_LOC="${geo_line#*	}"
        [[ -z "$IP_ASN" ]] && IP_ASN="Unknown ASN"
        [[ -z "$IP_LOC" || "$IP_LOC" == "$IP_ASN" ]] && IP_LOC="Unknown Location"
        rm -rf "$probe_dir"

        # 仅在探测有效时写入缓存，避免失败/缺依赖结果长期污染
        if [[ "$PUBLIC_IPV4" != "无法获取" && "$IP_ASN" != "Unknown ASN" && "$IP_ASN" != *"需先安装"* ]]; then
            {
                printf 'PUBLIC_IPV4=%q\n' "$PUBLIC_IPV4"
                printf 'PUBLIC_IPV6=%q\n' "$PUBLIC_IPV6"
                printf 'IP_ASN=%q\n' "$IP_ASN"
                printf 'IP_LOC=%q\n' "$IP_LOC"
            } > "$NET_CACHE_FILE" 2>/dev/null && chmod 600 "$NET_CACHE_FILE" 2>/dev/null || true
        fi
    fi

    if [[ "$LOCAL_IP" == "$PUBLIC_IPV4" && "$PUBLIC_IPV4" != "无法获取" ]]; then
        LOCAL_IP_STR="同公网 IPv4 (网卡直通)"
    else
        LOCAL_IP_STR="$LOCAL_IP"
    fi
}

# ==========================================
# 模块 1：系统基础与生产基线设置
# ==========================================
setup_hostname() {
    ui_clear
    local cur_hostname new_hostname tmp_hosts
    cur_hostname=$(hostname)
    ui_header "系统主机名 (Hostname) 设置"
    echo -e " ${BLUE}当前主机名:${RESET} ${GREEN}${cur_hostname}${RESET}"
    ui_line "-"
    read -r -p "请输入新的主机名 (仅支持字母/数字/连字符/点，输入 0 或直接回车取消): " new_hostname
    new_hostname=$(echo "$new_hostname" | tr -d '[:space:]')

    if [[ -z "$new_hostname" || "$new_hostname" == "0" ]]; then
        return
    fi

    if [[ ! "$new_hostname" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*$ ]]; then
        echo -e "${RED}错误：主机名格式无效！仅允许字母、数字、连字符(-)及点(.)，且不能以连字符开头或结尾。${RESET}"
        pause_return
        return
    fi

    confirm_action "确认将主机名从 ${cur_hostname} 修改为 ${new_hostname} 吗？" || return

    if ! hostnamectl set-hostname "$new_hostname" 2>/dev/null; then
        hostname "$new_hostname" 2>/dev/null || true
        echo "$new_hostname" > /etc/hostname
    fi

    cp -a /etc/hosts /etc/hosts.bak 2>/dev/null || true
    tmp_hosts=$(mktemp)
    if grep -q "^127\.0\.1\.1" /etc/hosts 2>/dev/null; then
        awk -v h="$new_hostname" '
            /^127\.0\.1\.1/ { print "127.0.1.1\t" h; next }
            { print }
        ' /etc/hosts > "$tmp_hosts" && atomic_replace_file "$tmp_hosts" /etc/hosts 644
    else
        cat /etc/hosts > "$tmp_hosts"
        printf '127.0.1.1\t%s\n' "$new_hostname" >> "$tmp_hosts"
        atomic_replace_file "$tmp_hosts" /etc/hosts 644
    fi
    audit_log "HOSTNAME_SET" "old=${cur_hostname} new=${new_hostname}"
    echo -e "${GREEN}主机名已成功设置为: ${new_hostname} (已同步更新 /etc/hosts)${RESET}"
    pause_return
}

remove_single_swap_item() {
    local sw_path="$1"
    local sw_type="$2"
    local clean_path
    clean_path=$(printf '%s' "$sw_path" | sed 's/\\040(deleted)$//')

    # OOM 安全预检：读取失败时默认兜底为 0，绝不放行未知状态卸载
    local avail_mem_kb used_swap_kb
    avail_mem_kb=$(awk '/MemAvailable:/ {print $2; exit}' /proc/meminfo 2>/dev/null || echo 0)
    avail_mem_kb=${avail_mem_kb:-0}
    used_swap_kb=$(awk -v p="$sw_path" '$1==p {print $4; exit}' /proc/swaps 2>/dev/null || echo 0)
    used_swap_kb=${used_swap_kb:-0}

    if (( avail_mem_kb == 0 )) || (( used_swap_kb > avail_mem_kb )); then
        echo -e "${RED}拦截：当前可用物理内存 ($((avail_mem_kb/1024)) MB) 不足以容纳该 Swap 已用数据 ($((used_swap_kb/1024)) MB) 或内存状态未知！${RESET}"
        return 1
    fi

    local dev_real="" dev_uuid="" dev_partuuid=""
    dev_real=$(readlink -f "$clean_path" 2>/dev/null || echo "$clean_path")
    if [[ -b "$clean_path" ]] && command -v blkid >/dev/null 2>&1; then
        dev_uuid=$(blkid -s UUID -o value "$clean_path" 2>/dev/null || true)
        dev_partuuid=$(blkid -s PARTUUID -o value "$clean_path" 2>/dev/null || true)
    fi

    echo -e "${YELLOW}--> 正在卸载 Swap: ${clean_path} ...${RESET}"
    if awk 'NR>1 {print $1}' /proc/swaps 2>/dev/null | grep -qxF "$sw_path"; then
        if ! swapoff "$clean_path" 2>/dev/null; then
            echo -e "${RED}卸载 ${clean_path} 失败！${RESET}"
            return 1
        fi
    fi

    cp -a /etc/fstab /etc/fstab.bak 2>/dev/null || true
    local tmp_fstab
    tmp_fstab=$(mktemp)
    awk -v target="$clean_path" -v treal="$dev_real" -v uuid="$dev_uuid" -v puuid="$dev_partuuid" '
        /^[[:space:]]*#/ || NF < 3 { print; next }
        ($3 == "swap" || $2 == "swap") {
            f1 = $1
            gsub(/["\047]/, "", f1)
            if (f1 == target || f1 == treal) next
            if (uuid != "" && (f1 == "UUID=" uuid || f1 == "/dev/disk/by-uuid/" uuid)) next
            if (puuid != "" && (f1 == "PARTUUID=" puuid || f1 == "/dev/disk/by-partuuid/" puuid)) next
        }
        { print }
    ' /etc/fstab > "$tmp_fstab" && atomic_replace_file "$tmp_fstab" /etc/fstab 644

    if [[ "$sw_type" == "file" || -f "$clean_path" ]] && [[ ! -b "$clean_path" ]]; then
        rm -f "$clean_path"
        echo -e "${GREEN}已成功卸载并删除物理文件: ${clean_path}${RESET}"
    else
        echo -e "${GREEN}已成功停用 Swap 分区并移除开机自动挂载: ${clean_path}${RESET}"
    fi

    if [[ "$clean_path" == "/swap.img" ]] && [[ -d /etc/cloud/cloud.cfg.d ]]; then
        cat > /etc/cloud/cloud.cfg.d/99-disable-swap.cfg <<'EOF'
swap:
  size: 0
EOF
        echo -e "${CYAN}--> 已写入 /etc/cloud/cloud.cfg.d/99-disable-swap.cfg 防止 cloud-init 重建 /swap.img${RESET}"
    fi
    audit_log "SWAP_REMOVE" "path=${clean_path} type=${sw_type}"
    return 0
}

manage_swap() {
    while true; do
        local -a swap_lines=()
        mapfile -t swap_lines < <(awk 'NR>1 {print $1, $2, int($3/1024), int($4/1024)}' /proc/swaps 2>/dev/null)

        local cur_swappiness="60"
        if [[ -r /proc/sys/vm/swappiness ]]; then
            read -r cur_swappiness < /proc/sys/vm/swappiness 2>/dev/null || cur_swappiness="60"
        fi

        ui_frame_begin
        ui_frame_header "Swap 虚拟内存综合管理"
        ui_frame_add " ${BLUE}Swappiness 权重:${RESET} ${WHITE}${cur_swappiness}${RESET} (数值越小越优先使用物理内存)"
        ui_frame_line "-"

        if [[ ${#swap_lines[@]} -eq 0 ]]; then
            ui_frame_add " ${YELLOW}当前状态: 系统中未启用任何 Swap 虚拟内存${RESET}"
        else
            ui_frame_add " ${BLUE}序号  路径名称            类型        总大小      已使用${RESET}"
            local idx=0 line s_name s_type s_size s_used fmt_line
            for line in "${swap_lines[@]}"; do
                idx=$((idx+1))
                read -r s_name s_type s_size s_used <<< "$line"
                printf -v fmt_line "  ${WHITE}%-4s${RESET} %-19s %-11s ${GREEN}%-11s${RESET} ${YELLOW}%s${RESET}" "[${idx}]" "$s_name" "$s_type" "${s_size} MB" "${s_used} MB"
                ui_frame_add "$fmt_line"
            done
        fi

        ui_frame_line "-"
        ui_frame_add "  1. 创建 / 修改 Swap 容量 (安全替换模式)"
        ui_frame_add "  2. 彻底删除所有 Swap (高危操作需二次确认)"
        ui_frame_add "  3. 按序号单独删除指定 Swap 项"
        ui_frame_add "  4. 调整 vm.swappiness 参数 (推荐 10)"
        ui_frame_add "  0. 返回上一级"
        ui_frame_line "="
        ui_frame_flush
        local sw_choice=""
        read -r -p "请选择操作 [0-4]: " sw_choice

        case "$sw_choice" in
            1)
                if is_container_env; then
                    echo -e "${RED}警告：当前处于容器虚拟化环境 ($(detect_virt_type))，通常无法在容器内挂载 Swap。${RESET}"
                    confirm_action "仍要尝试创建 Swap 吗？" || continue
                fi
                echo ""
                local swap_size=""
                read -r -p "请输入目标 Swap 大小 (单位 MB，如 1024 代表 1GB，输入 0 取消): " swap_size
                swap_size=$(echo "$swap_size" | tr -d '[:space:]')
                if [[ "$swap_size" == "0" || -z "$swap_size" ]]; then
                    continue
                elif [[ ! "$swap_size" =~ ^[0-9]+$ || "$swap_size" -lt 64 ]]; then
                    echo -e "${RED}输入无效！请输入不小于 64 的纯数字 (单位 MB)。${RESET}"
                    sleep 1.5
                    continue
                fi

                local free_disk_mb root_dev reclaim_mb=0 line s_name s_type s_size _
                free_disk_mb=$(df -Pm / | awk 'NR==2 {print $4}')
                free_disk_mb=${free_disk_mb:-0}
                root_dev=$(stat -c '%d' / 2>/dev/null || echo "")

                for line in "${swap_lines[@]+"${swap_lines[@]}"}"; do
                    read -r s_name s_type s_size _ <<< "$line"
                    if [[ "$s_type" == "file" && -n "$root_dev" ]]; then
                        local f_dev
                        f_dev=$(stat -c '%d' "$s_name" 2>/dev/null || echo "")
                        [[ "$f_dev" == "$root_dev" ]] && reclaim_mb=$((reclaim_mb + s_size))
                    fi
                done

                if (( free_disk_mb + reclaim_mb < swap_size + 512 )); then
                    echo -e "${RED}错误：根目录可用磁盘空间不足 (${free_disk_mb} MB + 可回收 ${reclaim_mb} MB)，至少需保留 512 MB 富余！${RESET}"
                    pause_return
                    continue
                fi

                local swap_target="/swapfile.new"
                local need_delete_first=0
                if (( free_disk_mb < swap_size + 512 )); then
                    echo -e "${YELLOW}提示：当前剩余空间 (${free_disk_mb} MB) 不足以新旧 Swap 并存，需要先卸载旧文件型 Swap 再创建。${RESET}"
                    confirm_action "确认先删除现有文件型 Swap 再创建吗？" || continue
                    need_delete_first=1
                fi

                if [[ "$need_delete_first" -eq 1 ]]; then
                    local clean_ok=1
                    for line in "${swap_lines[@]+"${swap_lines[@]}"}"; do
                        read -r s_name s_type _ _ <<< "$line"
                        if [[ "$s_type" == "file" ]]; then
                            remove_single_swap_item "$s_name" "$s_type" || { clean_ok=0; break; }
                        fi
                    done
                    if [[ "$clean_ok" -eq 0 ]]; then
                        pause_return
                        continue
                    fi
                    rm -f /swapfile
                    swap_target="/swapfile"
                fi

                local swap_interrupted=0
                cleanup_swap_tmp() {
                    swap_interrupted=1
                    if [[ -f /swapfile.new ]]; then
                        swapoff /swapfile.new 2>/dev/null || true
                        rm -f /swapfile.new
                    fi
                }
                trap cleanup_swap_tmp INT TERM HUP

                local root_fstype create_ok=0
                root_fstype=$(df -PT / | awk 'NR==2 {print $2}')
                echo -e "${YELLOW}--> 正在创建 ${swap_size} MB Swap (${swap_target}) ...${RESET}"
                if [[ "$root_fstype" == "btrfs" ]]; then
                    if command -v btrfs >/dev/null 2>&1 && btrfs filesystem mkswapfile --size "${swap_size}m" "$swap_target" 2>/dev/null; then
                        swapon "$swap_target" && create_ok=1
                    else
                        truncate -s 0 "$swap_target"
                        chattr +C "$swap_target" 2>/dev/null || true
                        dd if=/dev/zero of="$swap_target" bs=1M count="$swap_size" status=progress && \
                            chmod 600 "$swap_target" && mkswap "$swap_target" >/dev/null && swapon "$swap_target" && create_ok=1
                    fi
                else
                    dd if=/dev/zero of="$swap_target" bs=1M count="$swap_size" status=progress && \
                        chmod 600 "$swap_target" && mkswap "$swap_target" >/dev/null && swapon "$swap_target" && create_ok=1
                fi

                if [[ "$create_ok" -eq 1 && "$swap_interrupted" -eq 0 ]]; then
                    if [[ "$swap_target" == "/swapfile.new" ]]; then
                        local unmount_ok=1
                        for line in "${swap_lines[@]+"${swap_lines[@]}"}"; do
                            read -r s_name s_type _ _ <<< "$line"
                            if [[ "$s_type" == "file" ]]; then
                                if ! remove_single_swap_item "$s_name" "$s_type"; then
                                    unmount_ok=0
                                    break
                                fi
                            fi
                        done
                        if [[ "$unmount_ok" -eq 1 ]]; then
                            if swapoff /swapfile.new 2>/dev/null; then
                                mv -f /swapfile.new /swapfile
                                swapon /swapfile
                            else
                                echo -e "${YELLOW}提示：/swapfile.new 卸载失败，将继续保持当前路径活跃挂载。${RESET}"
                                grep -qE "^/swapfile\.new[[:space:]]" /etc/fstab || {
                                    [[ -s /etc/fstab && "$(tail -c 1 /etc/fstab | wc -l)" -eq 0 ]] && echo "" >> /etc/fstab
                                    echo "/swapfile.new none swap sw 0 0" >> /etc/fstab
                                }
                            fi
                        else
                            echo -e "${RED}警告：旧 Swap 卸载失败，为避免覆盖正在使用的文件，已保留 /swapfile.new 挂载状态！${RESET}"
                        fi
                    fi
                    trap - INT TERM HUP
                    if [[ -f /swapfile ]] && ! grep -qE "^/swapfile[[:space:]]" /etc/fstab; then
                        [[ -s /etc/fstab && "$(tail -c 1 /etc/fstab | wc -l)" -eq 0 ]] && echo "" >> /etc/fstab
                        echo "/swapfile none swap sw 0 0" >> /etc/fstab
                    fi
                    audit_log "SWAP_CREATE" "size_mb=${swap_size}"
                    echo -e "\n${GREEN}Swap 已成功设置为 ${swap_size} MB！当前内存状态：${RESET}"
                    LC_ALL=C free -h
                else
                    cleanup_swap_tmp
                    trap - INT TERM HUP
                    echo -e "${RED}Swap 创建被中断或挂载失败！${RESET}"
                fi
                pause_return
                ;;
            2)
                if [[ ${#swap_lines[@]} -eq 0 ]]; then
                    local tmp_fstab
                    tmp_fstab=$(mktemp)
                    cp -a /etc/fstab /etc/fstab.bak 2>/dev/null || true
                    awk '/^[[:space:]]*#/ || NF < 3 {print; next} ($3=="swap" && ($1=="/swapfile" || $1=="/swap.img")) {next} {print}' /etc/fstab > "$tmp_fstab" && atomic_replace_file "$tmp_fstab" /etc/fstab 644
                    rm -f /swapfile /swap.img
                    echo -e "${YELLOW}当前没有运行中的 Swap，已精确清理 /etc/fstab 残留挂载项。${RESET}"
                else
                    confirm_danger "即将卸载并删除全部 ${#swap_lines[@]} 个 Swap！" || continue
                    local line s_name s_type _ _
                    for line in "${swap_lines[@]}"; do
                        read -r s_name s_type _ _ <<< "$line"
                        remove_single_swap_item "$s_name" "$s_type"
                    done
                    echo -e "\n${GREEN}全部清理完毕！当前内存状态：${RESET}"
                    LC_ALL=C free -h
                fi
                pause_return
                ;;
            3)
                if [[ ${#swap_lines[@]} -eq 0 ]]; then
                    echo -e "${YELLOW}当前没有任何活跃的 Swap 可供删除。${RESET}"
                    sleep 1.2
                    continue
                fi
                local del_idx=""
                read -r -p "请输入要删除的 Swap 序号 [1-${#swap_lines[@]}] (输入 0 取消): " del_idx
                if [[ "$del_idx" == "0" || -z "$del_idx" ]]; then
                    continue
                elif [[ "$del_idx" =~ ^[1-9][0-9]*$ ]] && (( del_idx <= ${#swap_lines[@]} )); then
                    local target_line="${swap_lines[$((del_idx-1))]}"
                    local t_name t_type _ _
                    read -r t_name t_type _ _ <<< "$target_line"
                    confirm_action "确认卸载并删除 Swap: ${t_name}？" || continue
                    remove_single_swap_item "$t_name" "$t_type"
                else
                    echo -e "${RED}序号输入无效！${RESET}"
                fi
                pause_return
                ;;
            4)
                local new_swp=""
                read -r -p "请输入新的 vm.swappiness 值 [0-100，推荐 10，回车取消]: " new_swp
                if [[ "$new_swp" =~ ^[0-9]+$ ]] && (( new_swp >= 0 && new_swp <= 100 )); then
                    mkdir -p /etc/sysctl.d
                    echo "vm.swappiness = ${new_swp}" > /etc/sysctl.d/99-swappiness.conf
                    sysctl -w vm.swappiness="$new_swp" >/dev/null 2>&1
                    audit_log "SWAP_SWAPPINESS" "value=${new_swp}"
                    echo -e "${GREEN}vm.swappiness 已持久化设置为 ${new_swp}！${RESET}"
                elif [[ -n "$new_swp" ]]; then
                    echo -e "${RED}请输入 0 到 100 之间的整数！${RESET}"
                fi
                pause_return
                ;;
            0) return ;;
            *) echo -e "${RED}无效选择${RESET}" && sleep 1 ;;
        esac
    done
}

# 精准同步 E-Shoes 配置文件中 listen/address 字段，避免全局误替换
sync_shoes_ipv6_stack() {
    local mode="$1" # disable | enable
    if [[ -f "$SHOES_CONF_FILE" ]]; then
        local was_active=0
        systemctl is-active --quiet shoes && was_active=1
        cp -a "$SHOES_CONF_FILE" "${SHOES_CONF_FILE}.bak_ipv6" 2>/dev/null || true

        if [[ "$mode" == "disable" ]] && grep -qE '^[[:space:]]*(address|listen):.*\[::\]:' "$SHOES_CONF_FILE"; then
            sed -i -E '/^[[:space:]]*(address|listen):/ s/\[::\]:/0.0.0.0:/g' "$SHOES_CONF_FILE"
            if [[ "$was_active" -eq 1 ]]; then
                if systemctl restart shoes >/dev/null 2>&1; then
                    echo -e "${CYAN}--> [联动保护] 已将 E-Shoes 监听切换为 0.0.0.0 并重启。${RESET}"
                else
                    echo -e "${RED}警告：E-Shoes 重启失败，正在回滚配置！${RESET}"
                    cp -a "${SHOES_CONF_FILE}.bak_ipv6" "$SHOES_CONF_FILE"
                    systemctl restart shoes >/dev/null 2>&1 || true
                fi
            fi
        elif [[ "$mode" == "enable" ]] && grep -qE '^[[:space:]]*(address|listen):.*0\.0\.0\.0:' "$SHOES_CONF_FILE"; then
            if [[ ! -d /proc/sys/net/ipv6 ]] || [[ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 1)" == "1" ]]; then
                echo -e "${YELLOW}--> [联动保护] 内核 IPv6 尚未生效，暂缓切换 E-Shoes 至 [::]。${RESET}"
                rm -f "${SHOES_CONF_FILE}.bak_ipv6"
                return 0
            fi
            sysctl -w net.ipv6.bindv6only=0 >/dev/null 2>&1 || true
            sed -i -E '/^[[:space:]]*(address|listen):/ s/0\.0\.0\.0:/[::]:/g' "$SHOES_CONF_FILE"
            if [[ "$was_active" -eq 1 ]]; then
                if systemctl restart shoes >/dev/null 2>&1; then
                    echo -e "${CYAN}--> [联动保护] 已恢复 E-Shoes [::] 双栈监听。${RESET}"
                else
                    echo -e "${RED}警告：E-Shoes 双栈重启失败，正在回滚！${RESET}"
                    cp -a "${SHOES_CONF_FILE}.bak_ipv6" "$SHOES_CONF_FILE"
                    systemctl restart shoes >/dev/null 2>&1 || true
                fi
            fi
        fi
        rm -f "${SHOES_CONF_FILE}.bak_ipv6"
        [[ -x /usr/local/bin/shoes-ip-sync ]] && /usr/local/bin/shoes-ip-sync --sync-ip >/dev/null 2>&1 || true
    fi
}

update_grub_ipv6_param() {
    local action="$1" # add | remove
    [[ -f /etc/default/grub ]] || return 0
    cp -a /etc/default/grub /etc/default/grub.bak 2>/dev/null || true
    local tmp_grub
    tmp_grub=$(mktemp)
    awk -v act="$action" '
        /^[[:space:]]*GRUB_CMDLINE_LINUX_DEFAULT=/ {
            line = $0
            sub(/^[[:space:]]*GRUB_CMDLINE_LINUX_DEFAULT=/, "", line)
            q = substr(line, 1, 1)
            if (q == "\"" || q == "\047") {
                val = substr(line, 2, length(line) - 2)
            } else {
                q = "\""
                val = line
            }
            gsub(/(^|[[:space:]])ipv6\.disable=1([[:space:]]|$)/, " ", val)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", val)
            gsub(/[[:space:]]+/, " ", val)
            if (act == "add") {
                val = (val == "" ? "ipv6.disable=1" : "ipv6.disable=1 " val)
            }
            print "GRUB_CMDLINE_LINUX_DEFAULT=" q val q
            next
        }
        { print }
    ' /etc/default/grub > "$tmp_grub" && atomic_replace_file "$tmp_grub" /etc/default/grub 644
    if [[ -d /etc/default/grub.d ]] && grep -rq "GRUB_CMDLINE_LINUX_DEFAULT" /etc/default/grub.d/ 2>/dev/null; then
        echo -e "${YELLOW}提示：检测到 /etc/default/grub.d/ 下存在覆盖配置，请确认其未覆盖 GRUB_CMDLINE_LINUX_DEFAULT。${RESET}"
    fi
    update-grub >/dev/null 2>&1 || true
}

manage_ipv6() {
    while true; do
        ui_frame_begin
        ui_frame_header "系统 IPv6 状态管理"
        ui_frame_add "  1. 温和禁用 IPv6 (禁外网/默认，保留 lo 防服务异常)"
        ui_frame_add "  2. 彻底禁用 IPv6 (内核 ipv6.disable=1，慎用)"
        ui_frame_add "  3. 恢复开启 IPv6 (移除禁用配置 + 自动同步 Shoes)"
        ui_frame_add "  0. 返回上一级"
        ui_frame_line "-"
        ui_frame_flush
        local ipv6_choice=""
        read -r -p "请选择操作 [0-3]: " ipv6_choice

        case "$ipv6_choice" in
            1)
                cat > /etc/sysctl.d/99-disable-ipv6.conf <<EOF
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
EOF
                sysctl --system >/dev/null 2>&1
                sync_shoes_ipv6_stack "disable"
                PUBLIC_IPV6="已禁用"
                invalidate_net_cache
                audit_log "IPV6_DISABLE" "mode=soft"
                echo -e "${GREEN}已通过 sysctl 温和禁用 IPv6 (保留 loopback IPv6 兼容本地服务)。${RESET}"
                pause_return ;;
            2)
                confirm_danger "彻底禁用内核级 IPv6 (包含 lo) 可能导致部分监听 [::1] 的本地服务异常！" || continue
                cat > /etc/sysctl.d/99-disable-ipv6.conf <<EOF
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv6.conf.lo.disable_ipv6 = 1
EOF
                sysctl --system >/dev/null 2>&1
                update_grub_ipv6_param "add"
                echo "blacklist ipv6" > /etc/modprobe.d/blacklist-ipv6.conf
                sync_shoes_ipv6_stack "disable"
                PUBLIC_IPV6="已禁用"
                invalidate_net_cache
                audit_log "IPV6_DISABLE" "mode=hard"
                echo -e "${GREEN}IPv6 已彻底禁用！${RESET}"
                pause_return ;;
            3)
                rm -f /etc/sysctl.d/99-disable-ipv6.conf /etc/modprobe.d/blacklist-ipv6.conf
                update_grub_ipv6_param "remove"
                if grep -qw "ipv6.disable=1" /proc/cmdline 2>/dev/null || [[ ! -d /proc/sys/net/ipv6 ]]; then
                    echo -e "${YELLOW}--> 已移除系统 IPv6 禁用配置，但当前内核携带了 ipv6.disable=1，需重启后生效。${RESET}"
                else
                    sysctl -w net.ipv6.conf.all.disable_ipv6=0 >/dev/null 2>&1
                    sysctl -w net.ipv6.conf.default.disable_ipv6=0 >/dev/null 2>&1
                    sysctl -w net.ipv6.conf.lo.disable_ipv6=0 >/dev/null 2>&1
                    sysctl -w net.ipv6.bindv6only=0 >/dev/null 2>&1
                    sysctl --system >/dev/null 2>&1
                    sync_shoes_ipv6_stack "enable"
                    PUBLIC_IPV6=$(fetch_v6)
                    invalidate_net_cache
                    echo -e "${GREEN}IPv6 已恢复开启！(当前状态: ${PUBLIC_IPV6})${RESET}"
                fi
                audit_log "IPV6_ENABLE" "status=ok"
                pause_return ;;
            0) return ;;
        esac
    done
}

menu_baseline_init() {
    while true; do
        ui_frame_begin
        ui_frame_header "生产基线初始化 (按需显式操作)"
        ui_frame_add "  1. 安装基础工具依赖 (curl/wget/socat/jq/cron/gnupg)"
        ui_frame_add "  2. 预览并执行系统安全更新 (apt-get upgrade)"
        ui_frame_add "  3. 配置 IPv4 优先 (/etc/gai.conf)"
        ui_frame_add "  4. 安装并启用 chrony 时间同步 (自动跳过容器)"
        ui_frame_add "  5. 启用 BBR + FQ 拥塞控制 (需内核支持)"
        ui_frame_add "  6. [仅 Debian] 配置官方 HTTPS Backports 源"
        ui_frame_add "  0. 返回上一级"
        ui_frame_line "="
        ui_frame_flush
        local b_ch=""
        read -r -p "请选择 [0-6]: " b_ch
        case "$b_ch" in
            1)
                apt-get update -y && apt-get "${APT_OPTS[@]}" install -y curl wget socat cron sudo jq bc ca-certificates gnupg lsb-release
                systemctl enable --now cron >/dev/null 2>&1 || true
                invalidate_net_cache
                audit_log "BASELINE_DEPS" "installed_base_tools"
                echo -e "${GREEN}基础工具依赖安装完成。${RESET}"
                pause_return ;;
            2)
                apt-get update -y
                echo -e "${YELLOW}--> 以下是待更新软件包预览 (-s 模拟)：${RESET}"
                apt-get -s upgrade | grep -E '^(Inst|Conf)' || echo "当前无可用更新。"
                echo ""
                confirm_action "确认对以上软件包执行实际升级吗？" || continue
                apt-get "${APT_OPTS[@]}" -y upgrade
                audit_log "BASELINE_UPGRADE" "executed"
                echo -e "${GREEN}系统更新完成。${RESET}"
                pause_return ;;
            3)
                if [[ -f /etc/gai.conf ]]; then
                    cp -a /etc/gai.conf /etc/gai.conf.bak 2>/dev/null || true
                    sed -i 's/#precedence ::ffff:0:0\/96  100/precedence ::ffff:0:0\/96  100/' /etc/gai.conf
                    grep -q "^precedence ::ffff:0:0/96  100" /etc/gai.conf || echo "precedence ::ffff:0:0/96  100" >> /etc/gai.conf
                else
                    echo "precedence ::ffff:0:0/96  100" > /etc/gai.conf
                fi
                audit_log "BASELINE_GAI" "ipv4_preferred"
                echo -e "${GREEN}已设置 IPv4 优先。${RESET}"
                pause_return ;;
            4)
                if is_container_env; then
                    echo -e "${YELLOW}提示：容器环境 ($(detect_virt_type)) 由宿主机同步时钟，无需安装 chrony。${RESET}"
                else
                    apt-get update -y && apt-get "${APT_OPTS[@]}" install -y chrony
                    systemctl enable --now chrony >/dev/null 2>&1 || systemctl enable --now chronyd >/dev/null 2>&1 || true
                    audit_log "BASELINE_CHRONY" "enabled"
                    echo -e "${GREEN}chrony 时间同步已配置。${RESET}"
                fi
                pause_return ;;
            5)
                if is_container_env; then
                    echo -e "${RED}拦截：容器环境无法修改宿主机内核 TCP 拥塞控制参数。${RESET}"
                    pause_return
                    continue
                fi
                modprobe tcp_bbr 2>/dev/null || true
                if sysctl net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw "bbr"; then
                    [[ -f /etc/sysctl.conf ]] && sed -i '/net.core.default_qdisc/d; /net.ipv4.tcp_congestion_control/d' /etc/sysctl.conf
                    mkdir -p /etc/sysctl.d
                    cat > /etc/sysctl.d/99-bbr-optimization.conf <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
                    sysctl --system >/dev/null 2>&1 || true
                    refresh_kernel_display
                    audit_log "BASELINE_BBR" "enabled"
                    echo -e "${GREEN}BBR + FQ 已启用并持久化！${RESET}"
                else
                    echo -e "${RED}当前内核不支持 BBR，已跳过写入以防 sysctl 报错。${RESET}"
                fi
                pause_return ;;
            6)
                if [[ "$OS_ID" != "debian" || -z "$OS_CODENAME" ]]; then
                    echo -e "${YELLOW}仅适用于带有完整 Codename 的 Debian 系统。${RESET}"
                    pause_return
                    continue
                fi
                local repo_comp="main contrib non-free non-free-firmware"
                [[ "$OS_VER" == "10" || "$OS_VER" == "11" ]] && repo_comp="main contrib non-free"
                local bp_file="/etc/apt/sources.list.d/${OS_CODENAME}-backports.list"
                echo "deb https://deb.debian.org/debian ${OS_CODENAME}-backports ${repo_comp}" > "$bp_file"
                # 单独测试该源列表文件，避免第三方源失效引发误删
                if apt-get -y update -o Dir::Etc::sourcelist="$bp_file" -o Dir::Etc::sourceparts="-" -o APT::Get::List-Cleanup="0" >/dev/null 2>&1; then
                    apt-get -y update >/dev/null 2>&1 || true
                    audit_log "BASELINE_BACKPORTS" "added=${OS_CODENAME}"
                    echo -e "${GREEN}已成功配置 HTTPS ${OS_CODENAME}-backports 源。${RESET}"
                else
                    rm -f "$bp_file"
                    echo -e "${YELLOW}无法连接或该版本暂无官方 backports 源，已自动回滚。${RESET}"
                fi
                pause_return ;;
            0) return ;;
            *) echo -e "${RED}无效选择${RESET}" && sleep 1 ;;
        esac
    done
}

menu_system_base() {
    while true; do
        ui_frame_begin
        ui_frame_header "[1] 系统基础与基线设置"
        ui_frame_add "  1. 修改 系统主机名 (Hostname)"
        ui_frame_add "  2. 管理 Swap 虚拟内存 (安全替换 / 删除)"
        ui_frame_add "  3. 管理 IPv6 状态 (温和/彻底禁用 / 恢复)"
        ui_frame_add "  4. 生产基线初始化 (按需安装工具/安全更新/Chrony/BBR)"
        ui_frame_add "  0. 返回主菜单"
        ui_frame_line "="
        ui_frame_flush
        local choice=""
        read -r -p "请选择 [0-4]: " choice
        case "$choice" in
            1) setup_hostname ;;
            2) manage_swap ;;
            3) manage_ipv6 ;;
            4) menu_baseline_init ;;
            0) return ;;
            *) echo -e "${RED}无效选择${RESET}" && sleep 1 ;;
        esac
    done
}

# ==========================================
# 模块 2：内核管理 (至少保留2个内核 / 物理机防护)
# ==========================================
purge_unused_kernels() {
    local CURRENT_KERNEL CURRENT_BASE CURRENT_MM
    CURRENT_KERNEL=$(uname -r)
    CURRENT_BASE=$(echo "$CURRENT_KERNEL" | grep -oE '^[0-9]+\.[0-9]+\.[0-9]+-[0-9]+' || echo "$CURRENT_KERNEL")
    CURRENT_MM=$(echo "$CURRENT_KERNEL" | grep -oE '^[0-9]+\.[0-9]+' || echo "")

    echo -e "${YELLOW}--> 正在扫描旧内核 (生产策略：强制保留当前运行内核 + 最新 1 个备用内核)...${RESET}"
    echo -e "${BLUE}当前运行中内核: ${CURRENT_KERNEL}${RESET}"

    local -a installed_vmlinuz=()
    local k_file k_ver backup_kernel=""
    while IFS= read -r k_file; do
        k_ver="${k_file#/boot/vmlinuz-}"
        if [[ "$k_ver" != "$CURRENT_KERNEL" ]]; then
            installed_vmlinuz+=("$k_ver")
        fi
    done < <(ls -1 /boot/vmlinuz-* 2>/dev/null | sort -V)

    if [[ ${#installed_vmlinuz[@]} -le 1 ]]; then
        echo -e "${GREEN}当前系统仅保留了运行内核及至多 1 个备用内核，无需清理。${RESET}"
        return 0
    fi

    backup_kernel="${installed_vmlinuz[$((${#installed_vmlinuz[@]}-1))]}"
    local BACKUP_BASE BACKUP_MM
    BACKUP_BASE=$(echo "$backup_kernel" | grep -oE '^[0-9]+\.[0-9]+\.[0-9]+-[0-9]+' || echo "$backup_kernel")
    BACKUP_MM=$(echo "$backup_kernel" | grep -oE '^[0-9]+\.[0-9]+' || echo "")
    echo -e "${GREEN}受保护的备用内核: ${backup_kernel}${RESET}"

    local -a pkgs_to_purge=()
    local pkg
    while IFS= read -r pkg; do
        [[ -z "$pkg" ]] && continue
        pkgs_to_purge+=("$pkg")
    done < <(
        dpkg -l | awk '$1=="ii" {sub(/:.*/, "", $2); print $2}' \
            | grep -E '^linux-(image|headers|modules|modules-extra|tools|kbuild)-[0-9]' \
            | grep -vF "$CURRENT_KERNEL" \
            | grep -vF "${CURRENT_BASE}-common" \
            | grep -vF "$backup_kernel" \
            | grep -vF "${BACKUP_BASE}-common" \
            | { if [[ -n "$CURRENT_MM" ]]; then grep -vE "^linux-kbuild-${CURRENT_MM}([.-]|$)"; else cat; fi; } \
            | { if [[ -n "$BACKUP_MM" ]]; then grep -vE "^linux-kbuild-${BACKUP_MM}([.-]|$)"; else cat; fi; }
    )

    if [[ ${#pkgs_to_purge[@]} -eq 0 ]]; then
        echo -e "${GREEN}没有检测到需要清理的冗余旧内核包。${RESET}"
        return 0
    fi

    echo -e "${YELLOW}以下旧内核包将被卸载：${RESET}"
    printf '  - %s\n' "${pkgs_to_purge[@]}"
    confirm_action "确认批量卸载以上 ${#pkgs_to_purge[@]} 个旧内核包吗？" || return 0

    # 标记主元包为手动安装，防止 autoremove 意外连带清除
    apt-mark manual "linux-image-amd64" "linux-image-arm64" "linux-image-cloud-amd64" "linux-image-cloud-arm64" "linux-virtual" "linux-generic" "linux-generic-hwe-${OS_VER}" >/dev/null 2>&1 || true
    apt-get "${APT_OPTS[@]}" purge -y "${pkgs_to_purge[@]}"
    update-grub 2>/dev/null || true
    audit_log "KERNEL_PURGE" "purged=${#pkgs_to_purge[@]} kept=${CURRENT_KERNEL},${backup_kernel}"
    echo -e "${GREEN}冗余旧内核已安全清理！${RESET}"
}

resolve_meta_kernel_version() {
    local meta_pkg="$1"
    local pinned_ver="${2:-}"
    local real_pkg=""

    if [[ -n "$pinned_ver" ]]; then
        real_pkg=$(LC_ALL=C apt-cache depends "${meta_pkg}=${pinned_ver}" 2>/dev/null | awk '/Depends:/ && /linux-image-[0-9]/ {print $2; exit}')
    fi
    if [[ -z "$real_pkg" ]]; then
        real_pkg=$(dpkg-query -W -f='${Depends}\n' "$meta_pkg" 2>/dev/null | tr ',' '\n' | grep -oE 'linux-image-(unsigned-)?[0-9][^[:space:],|()]+' | head -n 1 || true)
    fi
    if [[ -z "$real_pkg" ]]; then
        local mid_pkg
        mid_pkg=$(dpkg-query -W -f='${Depends}\n' "$meta_pkg" 2>/dev/null | tr ',' '\n' | grep -oE 'linux-image-[a-zA-Z0-9._-]+' | head -n 1 || true)
        if [[ -n "$mid_pkg" ]]; then
            real_pkg=$(dpkg-query -W -f='${Depends}\n' "$mid_pkg" 2>/dev/null | tr ',' '\n' | grep -oE 'linux-image-(unsigned-)?[0-9][^[:space:],|()]+' | head -n 1 || true)
        fi
    fi
    if [[ -n "$real_pkg" ]]; then
        echo "${real_pkg#linux-image-}" | sed -E 's/^unsigned-//; s/-unsigned$//'
    fi
}

resolve_candidate_kernel_version() {
    local meta_pkg="$1"
    local pinned_ver="${2:-}"
    local target_release="${3:-}"
    local cand_ver="" real_pkg="" mid_pkg=""

    if [[ -n "$pinned_ver" ]]; then
        cand_ver="$pinned_ver"
    elif [[ -n "$target_release" ]]; then
        cand_ver=$(LC_ALL=C apt-cache madison "$meta_pkg" 2>/dev/null | grep "$target_release" | head -n 1 | awk '{print $3}' || true)
    else
        cand_ver=$(LC_ALL=C apt-cache policy "$meta_pkg" 2>/dev/null | awk '/Candidate:/ {print $2; exit}' || true)
        [[ "$cand_ver" == "(none)" ]] && cand_ver=""
    fi

    local pkg_spec="${meta_pkg}${cand_ver:+=${cand_ver}}"
    real_pkg=$(LC_ALL=C apt-cache depends "$pkg_spec" 2>/dev/null | awk '/Depends:/ && /linux-image-(unsigned-)?[0-9]/ {print $2; exit}' || true)
    if [[ -z "$real_pkg" ]]; then
        mid_pkg=$(LC_ALL=C apt-cache depends "$pkg_spec" 2>/dev/null | awk '/Depends:/ && /linux-image-[a-zA-Z0-9._-]+/ {print $2; exit}' || true)
        if [[ -n "$mid_pkg" ]]; then
            real_pkg=$(LC_ALL=C apt-cache depends "$mid_pkg" 2>/dev/null | awk '/Depends:/ && /linux-image-(unsigned-)?[0-9]/ {print $2; exit}' || true)
        fi
    fi

    if [[ -n "$real_pkg" ]]; then
        echo "${real_pkg#linux-image-}" | sed -E 's/^unsigned-//; s/-unsigned$//'
    fi
}

is_kernel_installed() {
    local kver="${1:-}"
    [[ -n "$kver" && -f "/boot/vmlinuz-${kver}" ]] || return 1
    if dpkg-query -W -f='${Status}' "linux-image-${kver}" 2>/dev/null | grep -q "install ok installed"; then
        return 0
    fi
    if dpkg-query -W -f='${Status}' "linux-image-unsigned-${kver}" 2>/dev/null | grep -q "install ok installed"; then
        return 0
    fi
    if dpkg-query -W -f='${Status}' "linux-image-${kver}-unsigned" 2>/dev/null | grep -q "install ok installed"; then
        return 0
    fi
    return 1
}

force_boot_target_kernel() {
    local target_k="${1:-}"
    if [[ -z "$target_k" ]]; then
        target_k=$(ls -1 /boot/vmlinuz-* 2>/dev/null | sed 's|/boot/vmlinuz-||' | sort -V | tail -n 1)
    fi
    if [[ -z "$target_k" || ! -f /etc/default/grub ]]; then
        echo -e "${YELLOW}提示：未检测到目标内核或 GRUB 配置，跳过锁定。${RESET}"
        return 1
    fi

    local boot_fs boot_src boot_type
    boot_fs=$(df -PT /boot 2>/dev/null | awk 'NR==2 {print $2}' || echo "")
    boot_src=$(df -PT /boot 2>/dev/null | awk 'NR==2 {print $1}' || echo "")
    if [[ -n "$boot_src" ]] && command -v lsblk >/dev/null 2>&1; then
        boot_type=$(lsblk -no TYPE "$boot_src" 2>/dev/null | head -n 1 || echo "")
        if [[ "$boot_type" == "lvm" || "$boot_type" == raid* ]]; then
            echo -e "${YELLOW}警告：/boot 位于 ${boot_type} 设备，部分 GRUB 环境可能无法写入 grubenv，GRUB_DEFAULT=saved 可能不生效。${RESET}"
        fi
    fi
    if [[ "$boot_fs" == "btrfs" || "$boot_fs" == "zfs" ]]; then
        echo -e "${YELLOW}警告：/boot 位于 ${boot_fs} 文件系统，GRUB 可能无法写入 grubenv，GRUB_DEFAULT=saved 可能不生效。${RESET}"
    fi

    echo -e "${CYAN}锁定目标引导内核: ${target_k}${RESET}"
    cp -a /etc/default/grub /etc/default/grub.bak 2>/dev/null || true
    if grep -qE '^[[:space:]]*GRUB_DEFAULT=' /etc/default/grub; then
        sed -i -E 's/^[[:space:]]*GRUB_DEFAULT=.*/GRUB_DEFAULT=saved/' /etc/default/grub
    else
        echo 'GRUB_DEFAULT=saved' >> /etc/default/grub
    fi
    [[ -d /etc/default/grub.d ]] && echo 'GRUB_DEFAULT=saved' > /etc/default/grub.d/99-vps-grub-default.cfg
    update-grub >/dev/null 2>&1 || true

    [[ -f /boot/grub/grub.cfg ]] || return 1

    local grub_target
    grub_target=$(awk -v k="$target_k" '
        function extract_title(line) {
            if (match(line, /\047[^\047]+\047/)) return substr(line, RSTART + 1, RLENGTH - 2)
            if (match(line, /"[^"]+"/)) return substr(line, RSTART + 1, RLENGTH - 2)
            return ""
        }
        function extract_id(line,    rest) {
            if (match(line, /\$menuentry_id_option[[:space:]]+\047[^\047]+\047/)) {
                rest = substr(line, RSTART, RLENGTH)
                sub(/^.*\047/, "", rest)
                sub(/\047$/, "", rest)
                return rest
            }
            if (match(line, /\$menuentry_id_option[[:space:]]+"[^"]+"/)) {
                rest = substr(line, RSTART, RLENGTH)
                sub(/^.*"/, "", rest)
                sub(/"$/, "", rest)
                return rest
            }
            return ""
        }
        {
            if ($0 ~ /^[[:space:]]*submenu[[:space:]]+/) {
                sub_title = extract_title($0)
                sub_id = extract_id($0)
                sub_depth = depth
                in_sub = 1
            } else if ($0 ~ /^[[:space:]]*menuentry[[:space:]]+/) {
                title = extract_title($0)
                eid = extract_id($0)
                pos = index(title, k)
                if (pos > 0 && tolower(title) !~ /recovery/) {
                    next_ch = substr(title, pos + length(k), 1)
                    if (next_ch == "" || next_ch ~ /[[:space:]]/) {
                        if (in_sub && sub_id != "" && eid != "") print sub_id ">" eid
                        else if (!in_sub && eid != "") print eid
                        else if (in_sub && sub_title != "") print sub_title ">" title
                        else print title
                        exit
                    }
                }
            }
            depth += gsub(/\{/, "{") - gsub(/\}/, "}")
            if (in_sub && depth <= sub_depth) {
                in_sub = 0
                sub_title = ""
                sub_id = ""
            }
        }
    ' /boot/grub/grub.cfg 2>/dev/null)

    if [[ -n "$grub_target" ]]; then
        grub-set-default "$grub_target" 2>/dev/null || true
        echo -e "${GREEN}GRUB 引导已锁定为: ${grub_target}${RESET}"
        return 0
    fi
    echo -e "${RED}警告：未在 grub.cfg 中匹配到内核 (${target_k})，将按默认顺序引导。${RESET}"
    return 1
}

collect_running_kernel_protection() {
    local cur_k="${1:-$(uname -r)}"
    local awk_prog='
        BEGIN {
            core_cand["linux-image-" cur_k] = 1
            core_cand["linux-image-unsigned-" cur_k] = 1
            core_cand["linux-image-" cur_k "-unsigned"] = 1
            core_cand["linux-modules-" cur_k] = 1
            core_cand["linux-modules-extra-" cur_k] = 1
            core_cand["linux-headers-" cur_k] = 1
            core_cand["linux-tools-" cur_k] = 1
            core_cand["linux-cloud-tools-" cur_k] = 1
            core_cand["linux-buildinfo-" cur_k] = 1
        }
        function record_pkg(pkg, st, ver, raw_deps,    n, i, d, parts) {
            if (st != "install ok installed" || pkg == "") return
            sub(/:.*/, "", pkg)
            installed[pkg] = 1
            if (pkg ~ /^linux-(image|headers|virtual|generic|kvm)/) {
                kpkg_ver[pkg] = ver
            }
            gsub(/\([^)]*\)/, "", raw_deps)
            n = split(raw_deps, parts, /[,|]/)
            for (i = 1; i <= n; i++) {
                d = parts[i]
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", d)
                sub(/:.*/, "", d)
                if (d != "") {
                    deps[pkg, ++dep_cnt[pkg]] = d
                }
            }
            if (pkg in core_cand) {
                core[pkg] = 1
            }
        }
        END {
            # 1. META 向上闭包：仅从 CORE / META 向上追踪 linux-* 元包
            changed = 1
            while (changed) {
                changed = 0
                for (p in installed) {
                    if ((p in core) || (p in meta)) continue
                    if (p !~ /^linux-(image|headers|virtual|generic|kvm|cloud|aws|gcp|azure|tools)/) continue
                    cnt = dep_cnt[p] + 0
                    for (i = 1; i <= cnt; i++) {
                        d = deps[p, i]
                        if ((d in core) || (d in meta)) {
                            meta[p] = 1
                            changed = 1
                            break
                        }
                    }
                }
            }

            # 2. DEP 向下闭包：从 CORE 出发递归追踪运行内核直接/间接依赖的已安装包
            q_head = 1
            q_tail = 0
            for (p in core) {
                queue[++q_tail] = p
            }
            while (q_head <= q_tail) {
                cur = queue[q_head++]
                cnt = dep_cnt[cur] + 0
                for (i = 1; i <= cnt; i++) {
                    d = deps[cur, i]
                    if (!(d in installed)) continue
                    if ((d in core) || (d in meta) || (d in dep)) continue
                    dep[d] = 1
                    queue[++q_tail] = d
                }
            }

            for (p in core)     print "CORE\t" p
            for (p in meta)     print "META\t" p
            for (p in dep)      print "DEP\t" p
            for (p in kpkg_ver) print "KPKG\t" p "\t" kpkg_ver[p]
        }
    '

    if [[ -r /var/lib/dpkg/status ]]; then
        LC_ALL=C awk -v cur_k="$cur_k" '
            BEGIN { RS = ""; FS = "\n" }
            '"$awk_prog"'
            {
                pkg = ""; st = ""; ver = ""; raw_deps = ""
                for (i = 1; i <= NF; i++) {
                    line = $i
                    if (line ~ /^Package: /) {
                        pkg = substr(line, 10)
                    } else if (line ~ /^Status: /) {
                        st = substr(line, 9)
                    } else if (line ~ /^Version: /) {
                        ver = substr(line, 10)
                    } else if (line ~ /^Pre-Depends: /) {
                        raw_deps = (raw_deps == "" ? substr(line, 14) : raw_deps ", " substr(line, 14))
                    } else if (line ~ /^Depends: /) {
                        raw_deps = (raw_deps == "" ? substr(line, 10) : raw_deps ", " substr(line, 10))
                    }
                }
                record_pkg(pkg, st, ver, raw_deps)
            }
        ' /var/lib/dpkg/status 2>/dev/null
    else
        LC_ALL=C dpkg-query -W -f='${Status}\t${Package}\t${Version}\t${Pre-Depends}, ${Depends}\n' 2>/dev/null | \
            LC_ALL=C awk -F'\t' -v cur_k="$cur_k" '
                '"$awk_prog"'
                { record_pkg($2, $1, $3, $4) }
            '
    fi
}

uninstall_specific_kernel() {
    local CURRENT_KERNEL
    CURRENT_KERNEL=$(uname -r)

    while true; do
        local -A prot_core=() prot_meta=() prot_dep=()
        local -a k_pkgs=() k_vers=()
        local p_type p_name p_ver
        while IFS=$'\t' read -r p_type p_name p_ver; do
            [[ -z "$p_name" ]] && continue
            case "$p_type" in
                CORE) prot_core["$p_name"]=1 ;;
                META) prot_meta["$p_name"]=1 ;;
                DEP)  prot_dep["$p_name"]=1 ;;
                KPKG)
                    k_pkgs+=("$p_name")
                    k_vers+=("$p_ver")
                    ;;
            esac
        done < <(collect_running_kernel_protection "$CURRENT_KERNEL" | sort -t$'\t' -k1,1 -k2,2V)

        ui_frame_begin
        ui_frame_header "卸载指定内核包 (Pure + 依赖安全保护)"
        ui_frame_add " ${BLUE}当前运行内核:${RESET} ${GREEN}${CURRENT_KERNEL}${RESET}"
        ui_frame_line "-"

        if [[ ${#k_pkgs[@]} -eq 0 ]]; then
            ui_frame_add "${YELLOW}未检测到任何已安装的内核软件包。${RESET}"
            ui_frame_flush
            pause_return
            return 0
        fi

        local idx=0 removable_count=0 status_tag fmt_line pkg ver
        for (( idx=0; idx<${#k_pkgs[@]}; idx++ )); do
            pkg="${k_pkgs[$idx]}"
            ver="${k_vers[$idx]}"
            if [[ -n "${prot_core[$pkg]:-}" ]]; then
                status_tag="${GREEN}[当前运行-禁止卸载]${RESET}"
            elif [[ -n "${prot_meta[$pkg]:-}" ]]; then
                status_tag="${GREEN}[运行元包-禁止卸载]${RESET}"
            elif [[ -n "${prot_dep[$pkg]:-}" ]]; then
                status_tag="${CYAN}[运行依赖-禁止卸载]${RESET}"
            else
                status_tag="${YELLOW}[可卸载]${RESET}"
                removable_count=$((removable_count + 1))
            fi
            printf -v fmt_line "  ${WHITE}%-4s${RESET} %-38s %-14s %b" "[$((idx+1))]" "$pkg" "$ver" "$status_tag"
            ui_frame_add "$fmt_line"
        done

        ui_frame_line "-"
        if [[ "$removable_count" -eq 0 ]]; then
            ui_frame_add "${GREEN}当前系统中所有已安装内核包均为运行内核或其受保护组件，无可安全卸载项。${RESET}"
            ui_frame_flush
            pause_return
            return 0
        fi
        ui_frame_flush

        local sel_idx=""
        read -r -p "请输入要卸载的内核包序号 [1-${#k_pkgs[@]}] (输入 0 返回): " sel_idx
        sel_idx=$(echo "$sel_idx" | tr -d '[:space:]')
        if [[ "$sel_idx" == "0" || -z "$sel_idx" ]]; then
            return 0
        elif [[ ! "$sel_idx" =~ ^[1-9][0-9]*$ ]] || (( sel_idx > ${#k_pkgs[@]} )); then
            echo -e "${RED}序号输入无效！${RESET}"
            sleep 1
            continue
        fi

        local selected_pkg="${k_pkgs[$((sel_idx-1))]}"
        if [[ -n "${prot_core[$selected_pkg]:-}" || -n "${prot_meta[$selected_pkg]:-}" || -n "${prot_dep[$selected_pkg]:-}" ]]; then
            echo -e "${RED}高危拦截：${selected_pkg} 属于当前正在运行内核 (${CURRENT_KERNEL}) 的核心、元包或依赖组件，禁止卸载！${RESET}"
            pause_return
            continue
        fi

        # 精确展开目标卸载集（不手动塞入共享的 -common 或 linux-kbuild-*）
        local -a purge_targets=()
        local -A purge_targets_map=()
        local target_kver=""

        add_purge_target() {
            local candidate="$1"
            [[ -z "$candidate" ]] && return 0
            [[ -n "${prot_core[$candidate]:-}" || -n "${prot_meta[$candidate]:-}" || -n "${prot_dep[$candidate]:-}" ]] && return 0
            [[ -n "${purge_targets_map[$candidate]:-}" ]] && return 0
            if dpkg-query -W -f='${Status}' "$candidate" 2>/dev/null | grep -q "install ok installed"; then
                purge_targets+=("$candidate")
                purge_targets_map["$candidate"]=1
            fi
        }

        collect_kver_companion_pkgs() {
            local kv="$1"
            [[ -z "$kv" || "$kv" == "$CURRENT_KERNEL" ]] && return 0
            local comp
            for comp in \
                "linux-image-${kv}" \
                "linux-image-unsigned-${kv}" \
                "linux-image-${kv}-unsigned" \
                "linux-modules-${kv}" \
                "linux-modules-extra-${kv}" \
                "linux-headers-${kv}" \
                "linux-tools-${kv}" \
                "linux-cloud-tools-${kv}" \
                "linux-buildinfo-${kv}"; do
                add_purge_target "$comp"
            done
        }

        add_purge_target "$selected_pkg"

        if [[ "$selected_pkg" =~ ^linux-image-(unsigned-)?([0-9].*)$ ]]; then
            target_kver="${selected_pkg#linux-image-}"
            target_kver=$(echo "$target_kver" | sed -E 's/^unsigned-//; s/-unsigned$//')
            collect_kver_companion_pkgs "$target_kver"
        elif [[ "$selected_pkg" =~ ^linux-headers- ]]; then
            local hdr_dep
            while IFS= read -r hdr_dep; do
                [[ -z "$hdr_dep" ]] && continue
                add_purge_target "$hdr_dep"
            done < <(dpkg-query -W -f='${Depends}\n' "$selected_pkg" 2>/dev/null | tr ',' '\n' | grep -oE 'linux-headers-[0-9][^[:space:],|()]+' || true)
        else
            target_kver=$(resolve_meta_kernel_version "$selected_pkg" "")
            if [[ -n "$target_kver" && "$target_kver" != "$CURRENT_KERNEL" ]]; then
                local other_meta_holder=0 m_pkg m_deps
                while IFS=$'\t' read -r st m_pkg m_deps; do
                    [[ "$st" == "install ok installed" ]] || continue
                    m_pkg="${m_pkg%%:*}"
                    [[ "$m_pkg" == "$selected_pkg" ]] && continue
                    [[ -n "${purge_targets_map[$m_pkg]:-}" ]] && continue
                    [[ "$m_pkg" =~ ^linux-(image|virtual|generic|kvm|cloud|aws|gcp|azure) ]] || continue
                    if echo "$m_deps" | grep -qE "(^|[,|[:space:]])linux-image-(unsigned-)?${target_kver}(-unsigned)?([[:space:],|:()]|$)"; then
                        other_meta_holder=1
                        break
                    fi
                done < <(LC_ALL=C dpkg-query -W -f='${Status}\t${Package}\t${Depends}\n' 2>/dev/null)
                if [[ "$other_meta_holder" -eq 0 ]]; then
                    collect_kver_companion_pkgs "$target_kver"
                fi
            fi
        fi

        # 向上查找依赖 purge_targets 的已安装非受保护 linux-* 元包（防止残留孤立元包）
        local up_changed=1 up_pkg up_deps
        while [[ "$up_changed" -eq 1 ]]; do
            up_changed=0
            while IFS=$'\t' read -r st up_pkg up_deps; do
                [[ "$st" == "install ok installed" ]] || continue
                up_pkg="${up_pkg%%:*}"
                [[ "$up_pkg" =~ ^linux-(image|headers|virtual|generic|kvm|cloud|aws|gcp|azure|tools) ]] || continue
                [[ -n "${purge_targets_map[$up_pkg]:-}" ]] && continue
                [[ -n "${prot_core[$up_pkg]:-}" || -n "${prot_meta[$up_pkg]:-}" || -n "${prot_dep[$up_pkg]:-}" ]] && continue
                local t_item
                for t_item in "${purge_targets[@]}"; do
                    if echo "$up_deps" | grep -qE "(^|[,|[:space:]])${t_item}([[:space:],|:()]|$)"; then
                        add_purge_target "$up_pkg"
                        up_changed=1
                        break
                    fi
                done
            done < <(LC_ALL=C dpkg-query -W -f='${Status}\t${Package}\t${Depends}\n' 2>/dev/null)
        done

        if [[ ${#purge_targets[@]} -eq 0 ]]; then
            echo -e "${RED}未能匹配到可卸载的目标软件包。${RESET}"
            pause_return
            continue
        fi

        echo -e "${YELLOW}--> 正在锁定当前运行内核及其元包标记，并模拟依赖清理范围...${RESET}"
        local -a manual_mark_pkgs=()
        for pkg in "${!prot_core[@]}" "${!prot_meta[@]}"; do
            manual_mark_pkgs+=("$pkg")
        done
        if [[ ${#manual_mark_pkgs[@]} -gt 0 ]]; then
            apt-mark manual "${manual_mark_pkgs[@]}" >/dev/null 2>&1 || true
        fi

        # 模拟 1：基线孤立包（不清理与本次无关的历史孤儿包）
        local -A pre_auto_map=()
        while IFS= read -r pkg; do
            [[ -n "$pkg" ]] && pre_auto_map["${pkg%%:*}"]=1
        done < <(LC_ALL=C apt-get -s autoremove 2>/dev/null | awk '/^(Remv|Purg) / {print $2}')

        # 模拟 2：直接 purge 目标包
        local direct_sim=""
        if ! direct_sim=$(LC_ALL=C apt-get -s purge "${purge_targets[@]}" 2>&1); then
            echo -e "${RED}APT 直接卸载模拟失败，已中止操作！输出如下：${RESET}"
            echo "$direct_sim"
            pause_return
            continue
        fi
        local -a direct_pkgs=()
        local -A direct_map=()
        while IFS= read -r pkg; do
            pkg="${pkg%%:*}"
            [[ -n "$pkg" && -z "${direct_map[$pkg]:-}" ]] || continue
            direct_pkgs+=("$pkg")
            direct_map["$pkg"]=1
        done < <(printf '%s\n' "$direct_sim" | awk '/^(Remv|Purg) / {print $2}')

        # 模拟 3：含 --auto-remove 的级联卸载
        local auto_sim=""
        if ! auto_sim=$(LC_ALL=C apt-get -s purge --auto-remove "${purge_targets[@]}" 2>&1); then
            echo -e "${RED}APT 自动依赖清理模拟失败，已中止操作！输出如下：${RESET}"
            echo "$auto_sim"
            pause_return
            continue
        fi
        local -a exclusive_garbage_pkgs=()
        local -A garbage_map=()
        while IFS= read -r pkg; do
            pkg="${pkg%%:*}"
            [[ -z "$pkg" ]] && continue
            [[ -n "${direct_map[$pkg]:-}" ]] && continue
            [[ -n "${pre_auto_map[$pkg]:-}" ]] && continue
            [[ -n "${garbage_map[$pkg]:-}" ]] && continue
            exclusive_garbage_pkgs+=("$pkg")
            garbage_map["$pkg"]=1
        done < <(printf '%s\n' "$auto_sim" | awk '/^(Remv|Purg) / {print $2}')

        local -a final_purge_pkgs=("${direct_pkgs[@]}" "${exclusive_garbage_pkgs[@]+"${exclusive_garbage_pkgs[@]}"}")
        if [[ ${#final_purge_pkgs[@]} -eq 0 ]]; then
            echo -e "${YELLOW}模拟未产生任何待卸载软件包。${RESET}"
            pause_return
            continue
        fi

        # 终审模拟：严格核验最终 purge 清单
        local verified_sim=""
        if ! verified_sim=$(LC_ALL=C apt-get -s purge "${final_purge_pkgs[@]}" 2>&1); then
            echo -e "${RED}APT 终审卸载模拟失败，已中止操作！输出如下：${RESET}"
            echo "$verified_sim"
            pause_return
            continue
        fi
        local -a verified_pkgs=()
        local -A verified_map=()
        while IFS= read -r pkg; do
            pkg="${pkg%%:*}"
            [[ -n "$pkg" && -z "${verified_map[$pkg]:-}" ]] || continue
            verified_pkgs+=("$pkg")
            verified_map["$pkg"]=1
        done < <(printf '%s\n' "$verified_sim" | awk '/^(Remv|Purg) / {print $2}')

        # 硬性安全闸门：任何运行内核核心/元包/依赖，或关键系统引导包出现即中止
        local safety_blocked=0 has_non_linux=0
        for pkg in "${verified_pkgs[@]}"; do
            if [[ -n "${prot_core[$pkg]:-}" || -n "${prot_meta[$pkg]:-}" || -n "${prot_dep[$pkg]:-}" ]]; then
                echo -e "${RED}安全闸门拦截：模拟卸载清单包含当前运行内核受保护组件 (${pkg})，已强制中止！${RESET}"
                safety_blocked=1
                break
            fi
            if [[ "$pkg" =~ ^(linux-base|kmod|initramfs-tools(-core)?|dracut(-core)?|grub-.*|systemd|systemd-sysv|openssh-server|libc6|dpkg|apt|base-files|udev)$ ]]; then
                echo -e "${RED}安全闸门拦截：模拟卸载清单包含核心系统/引导包 (${pkg})，已强制中止！${RESET}"
                safety_blocked=1
                break
            fi
            [[ "$pkg" != linux-* ]] && has_non_linux=1
        done
        if [[ "$safety_blocked" -eq 1 ]]; then
            pause_return
            continue
        fi

        echo ""
        ui_line "-"
        echo -e "${BLUE}目标卸载内核及关联包 (${#direct_pkgs[@]}):${RESET}"
        printf '  - %s\n' "${direct_pkgs[@]}"
        if [[ ${#exclusive_garbage_pkgs[@]} -gt 0 ]]; then
            echo -e "${YELLOW}将同步清理的专属垃圾依赖 (${#exclusive_garbage_pkgs[@]}):${RESET}"
            printf '  - %s\n' "${exclusive_garbage_pkgs[@]}"
        else
            echo -e "${CYAN}无专属孤立依赖需要额外清理 (共享依赖已保留)。${RESET}"
        fi
        echo -e "${GREEN}受保护的当前运行内核: ${CURRENT_KERNEL}${RESET}"
        if [[ "$has_non_linux" -eq 1 ]]; then
            echo -e "${YELLOW}提示：待清理清单中包含非 linux-* 前缀的孤立依赖包，请核对上方列表确认无误。${RESET}"
        fi

        # 检查卸载后剩余内核镜像数量
        local remain_vmlinuz=0 k_file k_ver
        while IFS= read -r k_file; do
            k_ver="${k_file#/boot/vmlinuz-}"
            if [[ -n "${verified_map[linux-image-${k_ver}]:-}" || -n "${verified_map[linux-image-unsigned-${k_ver}]:-}" || -n "${verified_map[linux-image-${k_ver}-unsigned]:-}" ]]; then
                continue
            fi
            remain_vmlinuz=$((remain_vmlinuz + 1))
        done < <(ls -1 /boot/vmlinuz-* 2>/dev/null)
        if (( remain_vmlinuz <= 1 )); then
            echo -e "${YELLOW}注意：卸载后系统将仅剩 ${remain_vmlinuz} 个内核镜像 (无额外备用回滚内核)。${RESET}"
        fi
        ui_line "-"

        confirm_danger "确认 Pure 卸载以上 ${#verified_pkgs[@]} 个软件包并清理其专属垃圾依赖吗？" || continue

        if apt-get "${APT_OPTS[@]}" purge -y "${final_purge_pkgs[@]}"; then
            # 清理 rc 残留配置与已卸载内核的 /lib/modules/<kver>
            if [[ -n "$target_kver" && "$target_kver" != "$CURRENT_KERNEL" ]]; then
                local -a rc_pkgs=()
                while IFS= read -r pkg; do
                    [[ -n "$pkg" ]] && rc_pkgs+=("$pkg")
                done < <(dpkg -l 2>/dev/null | awk -v kv="$target_kver" '$1=="rc" && index($2, kv) > 0 {sub(/:.*/, "", $2); print $2}')
                if [[ ${#rc_pkgs[@]} -gt 0 ]]; then
                    dpkg --purge "${rc_pkgs[@]}" >/dev/null 2>&1 || true
                fi

                local still_ii=0
                for pkg in "linux-image-${target_kver}" "linux-image-unsigned-${target_kver}" "linux-image-${target_kver}-unsigned" "linux-modules-${target_kver}" "linux-modules-extra-${target_kver}"; do
                    if dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "install ok installed"; then
                        still_ii=1
                        break
                    fi
                done
                if [[ "$still_ii" -eq 0 && -d "/lib/modules/${target_kver}" ]]; then
                    rm -rf "/lib/modules/${target_kver}"
                fi
            fi

            update-grub >/dev/null 2>&1 || true

            # 检查并修正可能指向被删内核的 GRUB saved_entry 或状态文件
            local need_repoint_grub=0
            if [[ -n "$target_kver" && -f "$TARGET_KERNEL_STATE" ]]; then
                local saved_state_k
                saved_state_k=$(tr -d '[:space:]' < "$TARGET_KERNEL_STATE" 2>/dev/null || true)
                if [[ "$saved_state_k" == "$target_kver" ]]; then
                    rm -f "$TARGET_KERNEL_STATE"
                    need_repoint_grub=1
                fi
            fi
            if [[ -n "$target_kver" ]] && command -v grub-editenv >/dev/null 2>&1; then
                if grub-editenv list 2>/dev/null | grep -qF "$target_kver"; then
                    need_repoint_grub=1
                fi
            fi
            if [[ "$need_repoint_grub" -eq 1 ]]; then
                echo -e "${YELLOW}--> 检测到原 GRUB 默认引导指向已卸载内核 (${target_kver})，正在重置为当前运行内核 (${CURRENT_KERNEL})...${RESET}"
                force_boot_target_kernel "$CURRENT_KERNEL" || true
            fi

            audit_log "KERNEL_UNINSTALL" "selected=${selected_pkg} purged=${#verified_pkgs[@]} garbage=${#exclusive_garbage_pkgs[@]}"
            echo -e "${GREEN}指定内核及专属垃圾依赖已 Pure 卸载干净！当前运行内核未受影响。${RESET}"
        else
            echo -e "${RED}卸载过程中发生错误，请检查以上 APT 输出！${RESET}"
        fi
        pause_return
    done
}

manage_kernel() {
    if is_container_env; then
        ui_clear
        echo -e "${RED}拦截：当前处于容器环境 (${VIRT_TYPE:-$(detect_virt_type)})，容器共享宿主机内核，禁止操作内核包！${RESET}"
        pause_return
        return
    fi

    local arch_cached="${SYS_ARCH:-$(dpkg --print-architecture 2>/dev/null || uname -m)}"
    local K_ARCH="amd64" virt_type="${VIRT_TYPE:-$(detect_virt_type)}"
    [[ "$arch_cached" == "arm64" ]] && K_ARCH="arm64"

    local DEBIAN_STABLE_PKG="linux-image-cloud-${K_ARCH}"
    if [[ "$virt_type" == "none" ]]; then
        DEBIAN_STABLE_PKG="linux-image-${K_ARCH}"
    fi

    while true; do
        ui_frame_begin
        ui_frame_header "[5] 系统内核管理 (虚拟化: ${virt_type})"
        if [[ "$OS_ID" == "debian" ]]; then
            ui_frame_add "  1. 安装 稳定版内核 (${DEBIAN_STABLE_PKG})"
            ui_frame_add "  2. 安装 Backports 最新内核 (${DEBIAN_STABLE_PKG})"
        else
            ui_frame_add "  1. 安装 稳定版内核 (linux-virtual)"
            ui_frame_add "  2. 安装 官方 HWE 最新内核"
        fi
        ui_frame_add "  3. 查看 当前已安装内核包"
        ui_frame_add "  4. 卸载 指定内核包 (仅非运行内核 / 彻底清理依赖)"
        ui_frame_add "  5. 清理 冗余旧内核 (强制保留当前 + 最新备用)"
        ui_frame_add "  0. 返回主菜单"
        ui_frame_line "="
        ui_frame_flush
        local kernel_choice=""
        read -r -p "请选择 [0-5]: " kernel_choice

        local target_kernel_ver=""
        local install_ok=0
        local target_meta_pkg="" pinned_ver="" target_release="" cand_kver=""

        case "$kernel_choice" in
            1|2)
                echo -e "${YELLOW}--> 正在刷新软件源并检测目标内核版本...${RESET}"
                apt-get update -y >/dev/null 2>&1 || apt-get update -y

                if [[ "$kernel_choice" == "1" ]]; then
                    if [[ "$OS_ID" == "debian" ]]; then
                        target_meta_pkg="${DEBIAN_STABLE_PKG}"
                        pinned_ver=$(LC_ALL=C apt-cache madison "${DEBIAN_STABLE_PKG}" | grep -v "backports" | awk '{print $3}' | sort -V | tail -n 1 || true)
                    else
                        target_meta_pkg="linux-virtual"
                    fi
                else
                    if [[ "$OS_ID" == "debian" ]]; then
                        target_meta_pkg="${DEBIAN_STABLE_PKG}"
                        if [[ -f "/etc/apt/sources.list.d/${OS_CODENAME}-backports.list" ]]; then
                            target_release="${OS_CODENAME}-backports"
                        fi
                    else
                        if apt-cache show "linux-generic-hwe-${OS_VER}" >/dev/null 2>&1; then
                            target_meta_pkg="linux-generic-hwe-${OS_VER}"
                        else
                            target_meta_pkg="linux-generic"
                        fi
                    fi
                fi

                cand_kver=$(resolve_candidate_kernel_version "$target_meta_pkg" "$pinned_ver" "$target_release")
                if [[ -n "$cand_kver" ]] && is_kernel_installed "$cand_kver"; then
                    if [[ "$(uname -r)" == "$cand_kver" ]]; then
                        echo -e "${GREEN}目标内核 (${cand_kver}) 已安装且正在运行，默认不进行更新。${RESET}"
                        pause_return
                    else
                        echo -e "${GREEN}目标内核 (${cand_kver}) 已安装在本地 (当前运行: $(uname -r))，默认不进行重复更新。${RESET}"
                        if confirm_action "是否仅将 GRUB 引导锁定为已安装的 ${cand_kver}？"; then
                            force_boot_target_kernel "$cand_kver"
                            echo "${cand_kver}" > "$TARGET_KERNEL_STATE"
                            audit_log "KERNEL_LOCK_EXISTING" "target=${cand_kver}"
                            if confirm_danger "是否立即重启以切入内核 ${cand_kver}？"; then
                                audit_log "SYSTEM_REBOOT" "reason=kernel_switch"
                                reboot
                            fi
                        fi
                    fi
                    continue
                fi

                echo -e " ${BLUE}当前运行内核:${RESET} ${WHITE}$(uname -r)${RESET}"
                echo -e " ${BLUE}目标安装内核:${RESET} ${GREEN}${cand_kver:-${target_meta_pkg}}${RESET}"
                confirm_action "确认安装/更新目标内核吗？" || continue

                if [[ "$kernel_choice" == "1" ]]; then
                    if [[ "$OS_ID" == "debian" ]]; then
                        if [[ -n "$pinned_ver" ]]; then
                            if LC_ALL=C apt-get "${APT_OPTS[@]}" install -y --allow-downgrades "${target_meta_pkg}=${pinned_ver}"; then
                                target_kernel_ver=$(resolve_meta_kernel_version "${target_meta_pkg}" "${pinned_ver}")
                                install_ok=1
                            fi
                        elif LC_ALL=C apt-get "${APT_OPTS[@]}" install -y "${target_meta_pkg}"; then
                            target_kernel_ver=$(resolve_meta_kernel_version "${target_meta_pkg}" "")
                            install_ok=1
                        fi
                    else
                        if LC_ALL=C apt-get "${APT_OPTS[@]}" install -y "${target_meta_pkg}"; then
                            target_kernel_ver=$(resolve_meta_kernel_version "${target_meta_pkg}" "")
                            install_ok=1
                        fi
                    fi
                else
                    if [[ -n "$target_release" ]]; then
                        if LC_ALL=C apt-get "${APT_OPTS[@]}" install -t "${target_release}" "${target_meta_pkg}" -y; then
                            target_kernel_ver=$(resolve_meta_kernel_version "${target_meta_pkg}" "")
                            install_ok=1
                        fi
                    else
                        if [[ "$OS_ID" == "debian" ]]; then
                            echo -e "${YELLOW}未配置 backports 源，将从主源安装最新内核...${RESET}"
                        fi
                        if LC_ALL=C apt-get "${APT_OPTS[@]}" install -y "${target_meta_pkg}"; then
                            target_kernel_ver=$(resolve_meta_kernel_version "${target_meta_pkg}" "")
                            install_ok=1
                        fi
                    fi
                fi
                ;;
            3)
                local cur_k
                cur_k=$(uname -r)
                local -A view_core=() view_meta=()
                local -a view_pkgs=() view_vers=()
                local vt vp vv
                while IFS=$'\t' read -r vt vp vv; do
                    [[ -z "$vp" ]] && continue
                    case "$vt" in
                        CORE) view_core["$vp"]=1 ;;
                        META) view_meta["$vp"]=1 ;;
                        KPKG) view_pkgs+=("$vp"); view_vers+=("$vv") ;;
                    esac
                done < <(collect_running_kernel_protection "$cur_k" | sort -t$'\t' -k1,1 -k2,2V)

                local k_out="" fmt_k i
                k_out+=" ${BLUE}当前运行内核:${RESET} ${GREEN}${cur_k}${RESET}\n"
                for (( i=0; i<${#view_pkgs[@]}; i++ )); do
                    vp="${view_pkgs[$i]}"
                    vv="${view_vers[$i]}"
                    if [[ -n "${view_core[$vp]:-}" ]]; then
                        printf -v fmt_k "  %-42s %-18s %b\n" "$vp" "$vv" "${GREEN}[当前运行]${RESET}"
                    elif [[ -n "${view_meta[$vp]:-}" ]]; then
                        printf -v fmt_k "  %-42s %-18s %b\n" "$vp" "$vv" "${CYAN}[运行元包]${RESET}"
                    else
                        printf -v fmt_k "  %-42s %s\n" "$vp" "$vv"
                    fi
                    k_out+="$fmt_k"
                done
                printf '%b' "$k_out"
                pause_return
                continue ;;
            4) uninstall_specific_kernel; continue ;;
            5) purge_unused_kernels; pause_return; continue ;;
            0)
                refresh_kernel_display
                return ;;
            *) echo -e "${RED}无效选择${RESET}"; sleep 1; continue ;;
        esac

        if [[ "$install_ok" -ne 1 ]]; then
            echo -e "${RED}内核安装失败，已中止 GRUB 锁定！${RESET}"
            pause_return
            continue
        fi

        if [[ -n "$target_kernel_ver" && "$target_kernel_ver" == "$(uname -r)" ]]; then
            echo -e "\n${GREEN}目标内核 (${target_kernel_ver}) 已为当前运行内核，无需重启。${RESET}"
            pause_return
            continue
        fi

        force_boot_target_kernel "$target_kernel_ver"
        echo "${target_kernel_ver}" > "$TARGET_KERNEL_STATE"
        audit_log "KERNEL_INSTALL" "target=${target_kernel_ver:-auto}"
        echo -e "\n${GREEN}内核安装完成！旧内核已保留用于故障回滚，重启后请观察业务稳定性再决定是否清理。${RESET}"
        if confirm_danger "是否立即重启服务器以应用新内核？"; then
            audit_log "SYSTEM_REBOOT" "reason=kernel_upgrade"
            reboot
        fi
    done
}

check_kernel_notice() {
    if [[ -f "$TARGET_KERNEL_STATE" ]]; then
        local expected_k cur_k
        expected_k=$(tr -d '[:space:]' < "$TARGET_KERNEL_STATE" 2>/dev/null || true)
        cur_k=$(uname -r)
        if [[ -n "$expected_k" && "$cur_k" == "$expected_k" ]]; then
            echo -e "${GREEN}[内核核验] 已成功切入目标内核 (${cur_k})。旧内核仍保留以供回退，确认稳定后可在 [5->5] 手动清理。${RESET}"
            rm -f "$TARGET_KERNEL_STATE"
            sleep 2
        elif [[ -n "$expected_k" ]]; then
            echo -e "${YELLOW}[内核提醒] 当前运行内核 (${cur_k}) 与上次安装的目标内核 (${expected_k}) 不一致，可能尚未重启或引导未生效。${RESET}"
            sleep 2
        fi
    fi
}

# ==============================================
# 模块 3：网络与节点服务 (E-Shoes 审计执行 / Caddy 校验热重载)
# ==============================================
run_eshoes() {
    ui_frame_begin
    ui_frame_header "E-Shoes 代理节点部署 (生产安全模式)"
    ui_frame_add "${YELLOW}安全提示：在生产环境直接执行远程第三方脚本存在供应链风险。${RESET}"
    ui_frame_add "  1. 使用本地已审计的脚本 (/root/eshoes.sh)"
    ui_frame_add "  2. 从 GitHub 拉取并人工复核 SHA256 与源码后再执行"
    ui_frame_add "  0. 返回"
    ui_frame_line "-"
    ui_frame_flush
    local es_ch=""
    read -r -p "请选择 [0-2]: " es_ch
    case "$es_ch" in
        1)
            if [[ -x /root/eshoes.sh ]]; then
                audit_log "ESHOES_RUN" "source=local"
                /root/eshoes.sh
                invalidate_net_cache
                PUBLIC_IPV4=$(fetch_v4)
                PUBLIC_IPV6=$(fetch_v6)
            else
                echo -e "${RED}未找到可执行文件 /root/eshoes.sh。${RESET}"
            fi
            pause_return ;;
        2)
            local eshoes_url="https://raw.githubusercontent.com/xtonly/E-Shoes/refs/heads/main/eshoes.sh"
            local tmp_sh
            tmp_sh=$(mktemp)
            if curl -fsSL -A "Mozilla/5.0" --connect-timeout 8 --max-time 20 "$eshoes_url" -o "$tmp_sh" 2>/dev/null; then
                if [[ -s "$tmp_sh" ]] && head -n 1 "$tmp_sh" | grep -q "^#!/bin/bash"; then
                    echo -e "${BLUE}SHA256:${RESET} $(sha256sum "$tmp_sh" | awk '{print $1}')"
                    echo -e "${BLUE}前 25 行预览:${RESET}"
                    head -n 25 "$tmp_sh"
                    ui_line "-"
                    if confirm_action "已完成人工复核，确认保存至 /root/eshoes.sh 并执行吗？"; then
                        mv -f "$tmp_sh" /root/eshoes.sh
                        chmod 700 /root/eshoes.sh
                        audit_log "ESHOES_RUN" "source=github"
                        /root/eshoes.sh
                        invalidate_net_cache
                        PUBLIC_IPV4=$(fetch_v4)
                        PUBLIC_IPV6=$(fetch_v6)
                    else
                        rm -f "$tmp_sh"
                    fi
                else
                    rm -f "$tmp_sh"
                    echo -e "${RED}拉取的脚本内容异常或头部不是 #!/bin/bash。${RESET}"
                fi
            else
                rm -f "$tmp_sh"
                echo -e "${RED}拉取脚本失败，请检查网络。${RESET}"
            fi
            pause_return ;;
        *) return ;;
    esac
}

check_caddy_installed() { command -v caddy >/dev/null 2>&1; }

check_port_running() {
    local upstream="${1:-}"
    local host port
    host=$(echo "$upstream" | sed -E 's#^https?://##; s#/.*$##; s/:[0-9]+$//')
    port=$(echo "$upstream" | grep -oE ':[0-9]{1,5}$' | tr -d ':' || true)
    if [[ "$host" != "127.0.0.1" && "$host" != "localhost" && "$host" != "[::1]" ]]; then
        echo -e "${BLUE}远端上游 (${host})${RESET}"
        return
    fi
    if ! is_valid_port "$port"; then
        echo -e "${YELLOW}未知端口${RESET}"
        return
    fi
    if ss -tuln | grep -qE ":${port}[[:space:]]"; then
        echo -e "${GREEN}本机活跃${RESET}"
    else
        echo -e "${RED}本机离线${RESET}"
    fi
}

install_caddy_from_github() {
    local dpkg_arch caddy_arch latest_ver tmp_dir
    dpkg_arch=$(dpkg --print-architecture)
    case "$dpkg_arch" in
        amd64) caddy_arch="amd64" ;;
        arm64) caddy_arch="arm64" ;;
        armhf) caddy_arch="armv7" ;;
        i386)  caddy_arch="386" ;;
        *)
            echo -e "${RED}不支持的 CPU 架构: ${dpkg_arch}${RESET}"
            return 1 ;;
    esac

    latest_ver=$(get_github_latest_tag "caddyserver/caddy" | sed 's/^v//')
    if [[ -z "$latest_ver" ]]; then
        echo -e "${RED}无法获取 Caddy 最新版本号，请检查网络后重试。${RESET}"
        return 1
    fi

    tmp_dir=$(mktemp -d)
    local dl_url="https://github.com/caddyserver/caddy/releases/download/v${latest_ver}/caddy_${latest_ver}_linux_${caddy_arch}.tar.gz"
    echo -e "${YELLOW}--> 正在从 GitHub 下载 Caddy v${latest_ver} (${caddy_arch})...${RESET}"

    if curl -fsSL -A "Mozilla/5.0" --connect-timeout 10 --max-time 60 "$dl_url" -o "${tmp_dir}/caddy.tar.gz" 2>/dev/null && \
       tar -xzf "${tmp_dir}/caddy.tar.gz" -C "$tmp_dir" caddy 2>/dev/null && \
       [[ -f "${tmp_dir}/caddy" ]]; then
        install -m 755 "${tmp_dir}/caddy" /usr/bin/caddy
        rm -rf "$tmp_dir"
    else
        rm -rf "$tmp_dir"
        echo -e "${RED}Caddy 下载或解压失败。${RESET}"
        return 1
    fi

    getent group caddy >/dev/null 2>&1 || groupadd --system caddy
    id -u caddy >/dev/null 2>&1 || useradd --system --gid caddy --create-home --home-dir /var/lib/caddy --shell /usr/sbin/nologin --comment "Caddy web server" caddy
    mkdir -p /etc/caddy /var/lib/caddy
    chown -R caddy:caddy /var/lib/caddy
    if [[ ! -f "$CADDYFILE" ]]; then
        cat > "$CADDYFILE" <<'EOF'
:80 {
    respond "Caddy is running!"
}
EOF
    fi

    if [[ ! -f /lib/systemd/system/caddy.service && ! -f /etc/systemd/system/caddy.service ]]; then
        cat > /etc/systemd/system/caddy.service <<'EOF'
[Unit]
Description=Caddy
Documentation=https://caddyserver.com/docs/
After=network.target network-online.target
Requires=network-online.target

[Service]
Type=notify
User=caddy
Group=caddy
ExecStart=/usr/bin/caddy run --environ --config /etc/caddy/Caddyfile
ExecReload=/usr/bin/caddy reload --config /etc/caddy/Caddyfile --force
TimeoutStopSec=5s
LimitNOFILE=1048576
PrivateTmp=true
ProtectSystem=full
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
EOF
    fi
    systemctl daemon-reload
    systemctl enable caddy >/dev/null 2>&1 || true
    systemctl restart caddy >/dev/null 2>&1 || return 1
    return 0
}

remove_caddy_domain_block() {
    local dom="$1"
    local file="${2:-$CADDYFILE}"
    local tmp_caddy
    tmp_caddy=$(mktemp)
    awk -v dom="$dom" '
        BEGIN {
            bmark = "# === VPS_MGR_SITE_BEGIN " dom " ==="
            emark = "# === VPS_MGR_SITE_END " dom " ==="
        }
        $0 == bmark { in_blk = 1; next }
        $0 == emark { in_blk = 0; next }
        in_blk { next }
        !skip {
            line = $0
            sub(/^[[:space:]]+/, "", line)
            first = line
            sub(/[[:space:]\{].*$/, "", first)
            if (first == dom && line ~ /^[^[:space:]#\{]+[[:space:]]*\{/) {
                skip = 1
                depth = gsub(/\{/, "{") - gsub(/\}/, "}")
                if (depth <= 0) skip = 0
                next
            }
        }
        skip {
            depth += gsub(/\{/, "{") - gsub(/\}/, "}")
            if (depth <= 0) skip = 0
            next
        }
        { print }
    ' "$file" > "$tmp_caddy" && atomic_replace_file "$tmp_caddy" "$file" 644
}

manage_caddy() {
    sync_caddy_records() {
        if [[ -f "$CADDYFILE" ]]; then
            awk '
                /^[[:space:]]*#/ { next }
                {
                    line = $0
                    sub(/^[[:space:]]+/, "", line)
                    if (depth == 0 && line ~ /^[^[:space:]#\{]+[[:space:]]*\{/) {
                        dom = line
                        sub(/[[:space:]\{].*$/, "", dom)
                    }
                    if (depth >= 1 && dom != "" && dom != ":80" && line ~ /^reverse_proxy[[:space:]]+/) {
                        split(line, parts, /[[:space:]]+/)
                        if (parts[2] != "") {
                            print dom " -> " parts[2]
                            dom = ""
                        }
                    }
                    depth += gsub(/\{/, "{") - gsub(/\}/, "}")
                    if (depth <= 0) {
                        depth = 0
                        dom = ""
                    }
                }
            ' "$CADDYFILE" > "$PROXY_CONFIG_FILE"
        else
            : > "$PROXY_CONFIG_FILE"
        fi
    }

    apply_caddy_config_safely() {
        local candidate_file="$1"
        if ! caddy validate --config "$candidate_file" --adapter caddyfile >/dev/null 2>&1; then
            echo -e "${RED}Caddyfile 语法校验失败 (caddy validate 未通过)，已拒绝应用！${RESET}"
            caddy validate --config "$candidate_file" --adapter caddyfile || true
            rm -f "$candidate_file"
            return 1
        fi
        cp -a "$CADDYFILE" "$BACKUP_CADDYFILE" 2>/dev/null || true
        atomic_replace_file "$candidate_file" "$CADDYFILE" 644
        if systemctl is-active --quiet caddy; then
            if systemctl reload caddy >/dev/null 2>&1; then
                return 0
            fi
        fi
        if systemctl restart caddy >/dev/null 2>&1 && systemctl is-active --quiet caddy; then
            return 0
        fi
        echo -e "${RED}Caddy 重载/重启失败，正在自动回滚配置...${RESET}"
        [[ -f "$BACKUP_CADDYFILE" ]] && cp -a "$BACKUP_CADDYFILE" "$CADDYFILE"
        systemctl restart caddy >/dev/null 2>&1 || true
        return 1
    }

    local caddy_ver=""
    if check_caddy_installed; then
        caddy_ver=$(caddy version 2>/dev/null | awk '{print $1}')
        [[ -n "$caddy_ver" ]] && caddy_ver=" (${caddy_ver})"
    fi

    while true; do
        local caddy_status
        caddy_status=$(systemctl is-active caddy 2>/dev/null || true)

        ui_frame_begin
        ui_frame_header "EasyCaddy 反向代理管理"
        if [[ "$caddy_status" == "active" ]]; then
            ui_frame_add " ${BLUE}核心组件:${RESET} ${GREEN}已安装且运行中${WHITE}${caddy_ver}${RESET}"
        elif check_caddy_installed; then
            ui_frame_add " ${BLUE}核心组件:${RESET} ${YELLOW}已安装，但服务未运行${WHITE}${caddy_ver}${RESET}"
        else
            ui_frame_add " ${BLUE}核心组件:${RESET} ${RED}未安装${RESET}"
        fi

        ui_frame_line "-"
        ui_frame_add "  1. 一键安装 Caddy"
        ui_frame_add "  2. 配置并启用反向代理 (带 validate 校验与热重载)"
        ui_frame_add "  3. 查看代理列表与状态"
        ui_frame_add "  4. 删除指定的反向代理配置"
        ui_frame_add "  5. 重载/重启 Caddy 服务"
        ui_frame_add "  6. 更新 Caddy 核心版本"
        ui_frame_add "  7. 彻底卸载 Caddy (高危需确认)"
        ui_frame_add "  0. 返回上一级"
        ui_frame_line "="
        ui_frame_flush
        local caddy_choice=""
        read -r -p "  请选择操作 [0-7]: " caddy_choice

        case "$caddy_choice" in
            1)
                if ! check_caddy_installed; then
                    if ! apt-get update -y || ! apt-get "${APT_OPTS[@]}" install -y debian-keyring debian-archive-keyring apt-transport-https curl jq gnupg; then
                        echo -e "${RED}前置依赖安装失败，已中止 Caddy 安装！${RESET}"
                        pause_return
                        continue
                    fi
                    local cloudsmith_ok=0
                    if curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg 2>/dev/null && \
                       [[ -s /usr/share/keyrings/caddy-stable-archive-keyring.gpg ]] && \
                       curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' -o /etc/apt/sources.list.d/caddy-stable.list 2>/dev/null && \
                       apt-get update -y && apt-get "${APT_OPTS[@]}" install -y caddy; then
                        cloudsmith_ok=1
                        echo -e "${GREEN}Caddy 官方源安装成功！${RESET}"
                    else
                        echo -e "${YELLOW}官方源不可达，切换至 GitHub 二进制包安装...${RESET}"
                        rm -f /etc/apt/sources.list.d/caddy-stable.list /usr/share/keyrings/caddy-stable-archive-keyring.gpg
                        if install_caddy_from_github; then
                            cloudsmith_ok=1
                            echo -e "${GREEN}Caddy 部署完成！${RESET}"
                        fi
                    fi
                    if [[ "$cloudsmith_ok" -eq 1 ]]; then
                        caddy_ver=$(caddy version 2>/dev/null | awk '{print $1}')
                        [[ -n "$caddy_ver" ]] && caddy_ver=" (${caddy_ver})"
                        audit_log "CADDY_INSTALL" "ok"
                        if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -qi "active"; then
                            ufw allow 80/tcp >/dev/null 2>&1 || true
                            ufw allow 443/tcp >/dev/null 2>&1 || true
                            ufw allow 443/udp >/dev/null 2>&1 || true
                        fi
                    fi
                else
                    echo -e "${GREEN}Caddy 已安装。${RESET}"
                fi
                pause_return ;;
            2)
                if ! check_caddy_installed; then
                    echo -e "${RED}请先安装 Caddy！${RESET}"
                    pause_return
                    continue
                fi
                local domain="" port=""
                read -r -p "输入域名 (例 nav.example.com): " domain
                read -r -p "输入上游端口 (1-65535，例 8080): " port
                domain=$(echo "$domain" | tr -d '[:space:]')
                port=$(echo "$port" | tr -d '[:space:]')
                if is_valid_domain "$domain" && is_valid_port "$port"; then
                    mkdir -p /etc/caddy
                    touch "$CADDYFILE"
                    local tmp_cand upstream="http://127.0.0.1:${port}"
                    tmp_cand=$(mktemp)
                    cp -a "$CADDYFILE" "$tmp_cand"
                    remove_caddy_domain_block "$domain" "$tmp_cand"
                    cat >> "$tmp_cand" <<EOF

# === VPS_MGR_SITE_BEGIN ${domain} ===
${domain} {
    reverse_proxy ${upstream}
}
# === VPS_MGR_SITE_END ${domain} ===
EOF
                    if apply_caddy_config_safely "$tmp_cand"; then
                        audit_log "CADDY_PROXY_ADD" "domain=${domain} upstream=${upstream}"
                        echo -e "${GREEN}代理已校验并热重载生效: ${domain} -> ${upstream}${RESET}"
                    fi
                else
                    echo -e "${RED}域名或端口 (1-65535) 格式无效！${RESET}"
                fi
                pause_return ;;
            3)
                sync_caddy_records
                if [[ -s "$PROXY_CONFIG_FILE" ]]; then
                    local lineno=0 line upstream status
                    while IFS= read -r line; do
                        lineno=$((lineno+1))
                        upstream=$(echo "$line" | awk -F' -> ' '{print $2}')
                        status=$(check_port_running "$upstream")
                        echo -e "  ${WHITE}${lineno})${RESET} ${line} [上游状态：${status}]"
                    done < "$PROXY_CONFIG_FILE"
                else
                    echo -e "${YELLOW}暂无代理记录。${RESET}"
                fi
                pause_return ;;
            4)
                sync_caddy_records
                if [[ -s "$PROXY_CONFIG_FILE" ]]; then
                    local lineno=0 line proxy_number=""
                    while IFS= read -r line; do lineno=$((lineno+1)); echo "  ${lineno}) ${line}"; done < "$PROXY_CONFIG_FILE"
                    read -r -p "输入要删除的编号 (输入 0 取消): " proxy_number
                    if [[ "$proxy_number" =~ ^[1-9][0-9]*$ ]] && (( proxy_number <= lineno )); then
                        local target_domain
                        target_domain=$(sed -n "${proxy_number}p" "$PROXY_CONFIG_FILE" | awk -F' -> ' '{print $1}')
                        if [[ -n "$target_domain" ]] && confirm_action "确认删除反代配置 [ ${target_domain} ] 吗？"; then
                            local tmp_cand
                            tmp_cand=$(mktemp)
                            cp -a "$CADDYFILE" "$tmp_cand"
                            remove_caddy_domain_block "$target_domain" "$tmp_cand"
                            if apply_caddy_config_safely "$tmp_cand"; then
                                audit_log "CADDY_PROXY_DEL" "domain=${target_domain}"
                                echo -e "${GREEN}已删除 [ ${target_domain} ] 并热重载生效！${RESET}"
                                sync_caddy_records
                            fi
                        fi
                    fi
                else
                    echo -e "${YELLOW}暂无代理记录可删除。${RESET}"
                fi
                pause_return ;;
            5)
                if systemctl is-active --quiet caddy && systemctl reload caddy >/dev/null 2>&1; then
                    echo -e "${GREEN}Caddy 配置已热重载！${RESET}"
                elif systemctl restart caddy >/dev/null 2>&1; then
                    echo -e "${GREEN}Caddy 服务已重启！${RESET}"
                else
                    echo -e "${RED}Caddy 重载/重启失败，请运行 caddy validate 检查。${RESET}"
                fi
                pause_return ;;
            6)
                if ! check_caddy_installed; then
                    echo -e "${RED}Caddy 尚未安装，请先使用选项 1 安装！${RESET}"
                    pause_return
                    continue
                fi
                if [[ -f "/etc/apt/sources.list.d/caddy-stable.list" ]] && dpkg-query -W -f='${Status}' caddy 2>/dev/null | grep -q "install ok installed"; then
                    apt-get update -y && apt-get "${APT_OPTS[@]}" install --only-upgrade -y caddy
                    if systemctl restart caddy >/dev/null 2>&1; then
                        echo -e "${GREEN}Caddy 官方源更新完成！${RESET}"
                    else
                        echo -e "${RED}Caddy 更新后重启失败，请检查 journalctl -u caddy！${RESET}"
                    fi
                elif install_caddy_from_github; then
                    echo -e "${GREEN}Caddy 已更新至最新版本！${RESET}"
                fi
                audit_log "CADDY_UPGRADE" "ok"
                caddy_ver=$(caddy version 2>/dev/null | awk '{print $1}')
                [[ -n "$caddy_ver" ]] && caddy_ver=" (${caddy_ver})"
                pause_return ;;
            7)
                confirm_danger "即将卸载 Caddy 并停止所有反向代理服务！" || continue
                systemctl stop caddy >/dev/null 2>&1 || true
                systemctl disable caddy >/dev/null 2>&1 || true
                apt-get remove --purge -y caddy >/dev/null 2>&1 || true
                rm -f /usr/bin/caddy /etc/systemd/system/caddy.service "$PROXY_CONFIG_FILE"
                rm -f /etc/apt/sources.list.d/caddy-stable.list /usr/share/keyrings/caddy-stable-archive-keyring.gpg
                if confirm_action "是否同时永久删除 /etc/caddy/Caddyfile 及备份？"; then
                    rm -f "$CADDYFILE" "$BACKUP_CADDYFILE"
                fi
                systemctl daemon-reload >/dev/null 2>&1 || true
                caddy_ver=""
                audit_log "CADDY_UNINSTALL" "ok"
                echo -e "${GREEN}Caddy 已卸载。${RESET}"
                pause_return ;;
            0) return ;;
        esac
    done
}

menu_services() {
    while true; do
        ui_frame_begin
        ui_frame_header "[2] 网络与节点服务"
        ui_frame_add "  1. 部署 E-Shoes 代理节点 (审计安全模式)"
        ui_frame_add "  2. 部署 EasyCaddy 反向代理系统"
        ui_frame_add "  0. 返回主菜单"
        ui_frame_line "="
        ui_frame_flush
        local choice=""
        read -r -p "请选择: " choice
        case "$choice" in
            1) run_eshoes ;;
            2) manage_caddy ;;
            0) return ;;
            *) echo -e "${RED}无效选择${RESET}" && sleep 1 ;;
        esac
    done
}

# ========================================================
# 模块 4：综合安全防御 (移除 before.rules 绕过 / TCP 握手校验)
# ========================================================
get_current_ssh_port() {
    local port=""
    if [[ -r /etc/systemd/system/ssh.socket.d/override.conf ]]; then
        port=$(awk -F'=' '/^[[:space:]]*ListenStream[[:space:]]*=/ {v=$2} END {gsub(/[[:space:]]/, "", v); if (v ~ /^[0-9]+$/) print v}' /etc/systemd/system/ssh.socket.d/override.conf 2>/dev/null || true)
    fi
    if [[ -z "$port" || ! "$port" =~ ^[0-9]+$ ]] && is_ssh_socket_used; then
        port=$(systemctl show -p Listen ssh.socket 2>/dev/null | grep -oE ':[0-9]+([[:space:]]|$)' | head -n 1 | tr -d ':[:space:]' || true)
    fi
    if [[ -z "$port" || ! "$port" =~ ^[0-9]+$ ]]; then
        port=$(grep -iE "^[[:space:]]*Port[[:space:]]+[0-9]+" /etc/ssh/sshd_config.d/*.conf /etc/ssh/sshd_config 2>/dev/null | head -n 1 | awk '{print $NF}' | tr -d '\r\n' || true)
    fi
    if [[ -z "$port" || ! "$port" =~ ^[0-9]+$ ]]; then
        port=$(sshd -T 2>/dev/null | awk 'tolower($1)=="port"{print $2; exit}' | tr -d '\r\n' || true)
    fi
    [[ -z "$port" || ! "$port" =~ ^[0-9]+$ ]] && port=22
    echo "$port"
}

cleanup_legacy_ssh_before_rules() {
    local f cleaned=0
    for f in "/etc/ufw/before.rules" "/etc/ufw/before6.rules"; do
        if [[ -f "$f" ]] && grep -q "SSH_ANTI_LOCKOUT_START" "$f" 2>/dev/null; then
            sed -i '/# === SSH_ANTI_LOCKOUT_START ===/,/# === SSH_ANTI_LOCKOUT_END ===/d' "$f"
            cleaned=1
        fi
    done
    if [[ "$cleaned" -eq 1 ]]; then
        echo -e "${CYAN}--> 已清理历史版本写入 before.rules 的无条件放行规则，恢复 UFW 策略与 Fail2Ban 控制力。${RESET}"
    fi
}

set_sshd_option() {
    local key="$1"
    local val="$2"
    local f tmp_f
    if grep -qiE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf([[:space:]]|$)' /etc/ssh/sshd_config 2>/dev/null; then
        mkdir -p /etc/ssh/sshd_config.d
        local dropin="/etc/ssh/sshd_config.d/00-vps-hardening.conf"
        touch "$dropin"
        sed -i -E "/^[[:space:]]*#?[[:space:]]*${key}[[:space:]]+/Id" "$dropin"
        echo "${key} ${val}" >> "$dropin"

        # 仅清理其他 *.conf 在 Match 块之前的全局区同名项，绝不破坏 Match 条件策略
        for f in /etc/ssh/sshd_config.d/*.conf; do
            [[ -f "$f" && "$f" != "$dropin" ]] || continue
            tmp_f=$(mktemp)
            awk -v k="$key" '
                BEGIN { in_match = 0; lk = tolower(k) }
                /^[[:space:]]*[Mm][Aa][Tt][Cc][Hh][[:space:]]+/ { in_match = 1; print; next }
                !in_match {
                    line = $0
                    sub(/^[[:space:]]+/, "", line)
                    split(line, arr, /[[:space:]]+/)
                    if (tolower(arr[1]) == lk) next
                }
                { print }
            ' "$f" > "$tmp_f" && atomic_replace_file "$tmp_f" "$f" 644
        done

        tmp_f=$(mktemp)
        awk -v k="$key" '
            BEGIN { in_match = 0; lk = tolower(k) }
            /^[[:space:]]*[Mm][Aa][Tt][Cc][Hh][[:space:]]+/ { in_match = 1; print; next }
            !in_match {
                line = $0
                sub(/^[[:space:]]+/, "", line)
                split(line, arr, /[[:space:]]+/)
                if (tolower(arr[1]) == lk) next
            }
            { print }
        ' /etc/ssh/sshd_config > "$tmp_f" && atomic_replace_file "$tmp_f" /etc/ssh/sshd_config 644
    else
        tmp_f=$(mktemp)
        awk -v k="$key" -v v="$val" '
            BEGIN { in_match = 0; inserted = 0; lk = tolower(k) }
            /^[[:space:]]*[Mm][Aa][Tt][Cc][Hh][[:space:]]+/ {
                if (!in_match && !inserted) { print k " " v; inserted = 1 }
                in_match = 1; print; next
            }
            !in_match {
                line = $0
                sub(/^[[:space:]]+/, "", line)
                split(line, arr, /[[:space:]]+/)
                if (tolower(arr[1]) == lk) {
                    if (!inserted) { print k " " v; inserted = 1 }
                    next
                }
            }
            { print }
            END { if (!in_match && !inserted) print k " " v }
        ' /etc/ssh/sshd_config > "$tmp_f" && atomic_replace_file "$tmp_f" /etc/ssh/sshd_config 644
    fi
}

update_fail2ban_sshd_option() {
    local key="$1"
    local val="$2"
    local jail_file="${3:-/etc/fail2ban/jail.d/99-vps-manager-sshd.local}"
    [[ -f "$jail_file" ]] || return 0
    local tmp_jail
    tmp_jail=$(mktemp)
    awk -v k="$key" -v v="$val" '
        /^\[/ {
            if (in_sshd && !updated) { print k " = " v; updated = 1 }
            in_sshd = ($0 ~ /^\[sshd\][[:space:]]*$/)
        }
        in_sshd && $0 ~ "^[[:space:]]*" k "[[:space:]]*=" {
            print k " = " v
            updated = 1
            next
        }
        { print }
        END { if (in_sshd && !updated) print k " = " v }
    ' "$jail_file" > "$tmp_jail" && atomic_replace_file "$tmp_jail" "$jail_file" 644
}

verify_ssh_banner_local() {
    local port="$1"
    local -a hosts=("127.0.0.1")
    [[ -d /proc/sys/net/ipv6 ]] && hosts+=("::1")
    if [[ -n "${LOCAL_IP:-}" && "${LOCAL_IP:-}" != "未分配" && "${LOCAL_IP:-}" != "127.0.0.1" ]]; then
        hosts+=("$LOCAL_IP")
    fi
    local h
    for h in "${hosts[@]}"; do
        if [[ "$h" == *:* ]]; then
            if command -v python3 >/dev/null 2>&1; then
                python3 -c '
import socket, sys
s = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
s.settimeout(2)
try:
    s.connect((sys.argv[1], int(sys.argv[2])))
    data = s.recv(64)
    sys.exit(0 if data.startswith(b"SSH-") else 1)
except Exception:
    sys.exit(1)
finally:
    s.close()
' "$h" "$port" 2>/dev/null && return 0
            fi
        else
            if command -v timeout >/dev/null 2>&1; then
                timeout 3 bash -c "exec 3<>\"/dev/tcp/${h}/${port}\" && head -n 1 <&3 | grep -q '^SSH-'" 2>/dev/null && return 0
            fi
        fi
    done
    ss -tln 2>/dev/null | grep -qE ":${port}[[:space:]]"
}

is_ufw_active() {
    command -v ufw >/dev/null 2>&1 || return 1
    if [[ -f /etc/ufw/ufw.conf ]]; then
        grep -qi '^ENABLED=yes' /etc/ufw/ufw.conf 2>/dev/null
        return $?
    fi
    LC_ALL=C ufw status 2>/dev/null | grep -qi "active"
}

manage_ufw() {
    while true; do
        local ufw_status
        if ! command -v ufw >/dev/null 2>&1; then
            ufw_status="${RED}未安装${RESET}"
        elif is_ufw_active; then
            ufw_status="${GREEN}运行中${RESET}"
        else
            ufw_status="${RED}未启用${RESET}"
        fi
        ui_frame_begin
        ui_frame_header "UFW 防火墙管理"
        ui_frame_add " ${BLUE}状态:${RESET} $ufw_status"
        ui_frame_line "-"
        ui_frame_add "  1. 安装并安全启用 UFW (启用前扫描对外监听端口)"
        ui_frame_add "  2. 放行端口 (Allow)"
        ui_frame_add "  3. 封禁端口 (Deny)"
        ui_frame_add "  4. 查看与删除规则"
        ui_frame_add "  5. 彻底卸载 UFW (高危需确认)"
        ui_frame_add "  0. 返回上一级"
        ui_frame_line "="
        ui_frame_flush
        local act=""
        read -r -p "  选择: " act
        case "$act" in
            1)
                local CURRENT_SSH_PORT ssh_cidr=""
                CURRENT_SSH_PORT=$(get_current_ssh_port)
                if ! command -v ufw >/dev/null 2>&1; then
                    if ! apt-get update -y || ! apt-get "${APT_OPTS[@]}" install -y ufw; then
                        echo -e "${RED}UFW 安装失败，已中止操作！${RESET}"
                        pause_return
                        continue
                    fi
                fi
                cleanup_legacy_ssh_before_rules

                echo -e "\n${YELLOW}--> 当前系统对外监听端口扫描结果 (非 127.0.0.1 / ::1)：${RESET}"
                ss -tulnp 2>/dev/null | awk 'NR==1 || ($5 !~ /^127\./ && $5 !~ /^\[?::1\]?:/)' || true
                ui_line "-"
                echo -e "${YELLOW}提醒：启用 UFW 默认拒绝入站后，上述未被放行的业务端口将被阻断！${RESET}"
                if command -v docker >/dev/null 2>&1 && systemctl is-active --quiet docker; then
                    echo -e "${RED}警告：检测到 Docker 运行中，Docker 默认直接操作 iptables 并绕过 UFW 规则！${RESET}"
                fi

                read -r -p "是否限制 SSH (${CURRENT_SSH_PORT}) 来源网段 (输入 CIDR 如 10.0.0.0/8，直接回车则对全网放行): " ssh_cidr
                ssh_cidr=$(echo "$ssh_cidr" | tr -d '[:space:]')
                if [[ -n "$ssh_cidr" ]]; then
                    if ! is_valid_cidr "$ssh_cidr"; then
                        echo -e "${RED}拦截：输入的来源网段 (${ssh_cidr}) 格式无效！已中止启用以防锁死。${RESET}"
                        pause_return
                        continue
                    fi
                    local mgr_ip=""
                    if [[ -n "${SSH_CLIENT:-}" ]]; then
                        mgr_ip=$(echo "${SSH_CLIENT:-}" | awk '{print $1}')
                    elif [[ -n "${SSH_CONNECTION:-}" ]]; then
                        mgr_ip=$(echo "${SSH_CONNECTION:-}" | awk '{print $1}')
                    fi
                    mgr_ip="${mgr_ip#::ffff:}"
                    if is_valid_ip "$mgr_ip" && command -v python3 >/dev/null 2>&1; then
                        if ! python3 -c '
import ipaddress, sys
ip = ipaddress.ip_address(sys.argv[1])
net = ipaddress.ip_network(sys.argv[2], strict=False)
sys.exit(0 if ip in net else 1)
' "$mgr_ip" "$ssh_cidr" 2>/dev/null; then
                            confirm_danger "高危告警：您当前管理 IP (${mgr_ip}) 不在 ${ssh_cidr} 内，启用后当前会话将被立刻踢出且无法再连！" || continue
                        fi
                    fi
                fi

                confirm_action "确认应用 default deny incoming 并启用 UFW 防火墙吗？" || continue

                ufw default deny incoming && ufw default allow outgoing
                if [[ -n "$ssh_cidr" ]]; then
                    if ! ufw allow from "$ssh_cidr" to any port "$CURRENT_SSH_PORT" proto tcp comment 'SSH-Port-Restricted'; then
                        echo -e "${RED}拦截：UFW 添加 SSH 放行规则失败，已中止启用防火墙！${RESET}"
                        pause_return
                        continue
                    fi
                else
                    if ! ufw allow "${CURRENT_SSH_PORT}/tcp" comment 'SSH-Port' >/dev/null 2>&1; then
                        echo -e "${RED}拦截：UFW 添加 SSH 放行规则失败，已中止启用防火墙！${RESET}"
                        pause_return
                        continue
                    fi
                fi
                ufw allow 80/tcp comment 'HTTP' >/dev/null 2>&1
                ufw allow 443/tcp comment 'HTTPS' >/dev/null 2>&1
                ufw allow 443/udp comment 'QUIC-HTTP3' >/dev/null 2>&1

                if [[ -f "$SHOES_ENV_FILE" ]]; then
                    local sh_ss sh_vl sh_at sp
                    sh_ss=$(grep '^SS_PORT=' "$SHOES_ENV_FILE" | awk -F'=' '{print $2}' | tr -d "\"' \r\n" || true)
                    sh_vl=$(grep '^VLESS_PORT=' "$SHOES_ENV_FILE" | awk -F'=' '{print $2}' | tr -d "\"' \r\n" || true)
                    sh_at=$(grep '^ANYTLS_PORT=' "$SHOES_ENV_FILE" | awk -F'=' '{print $2}' | tr -d "\"' \r\n" || true)
                    for sp in "$sh_ss" "$sh_vl" "$sh_at"; do
                        if is_valid_port "$sp"; then
                            ufw allow "${sp}/tcp" comment 'Shoes-Proxy' >/dev/null 2>&1
                            ufw allow "${sp}/udp" comment 'Shoes-Proxy' >/dev/null 2>&1
                        fi
                    done
                fi

                ufw --force enable
                audit_log "UFW_ENABLE" "ssh_port=${CURRENT_SSH_PORT} cidr=${ssh_cidr:-any}"
                echo -e "${GREEN}UFW 已安全启用！如有其他业务端口请使用选项 2 补充放行。${RESET}"
                pause_return ;;
            2)
                local pt=""
                read -r -p "输入放行端口或规则 (如 8080 或 8080/tcp): " pt
                [[ -n "$pt" ]] && ufw allow "$pt" && audit_log "UFW_ALLOW" "rule=${pt}"
                pause_return ;;
            3)
                local pt="" cur_ssh_p
                cur_ssh_p=$(get_current_ssh_port)
                read -r -p "输入封禁端口或规则: " pt
                pt=$(echo "$pt" | tr -d '[:space:]')
                if [[ -z "$pt" ]]; then
                    continue
                elif [[ "$pt" =~ ^${cur_ssh_p}(/tcp)?$ ]]; then
                    echo -e "${RED}高危拦截：禁止封禁当前正在使用的 SSH 端口 (${cur_ssh_p})！${RESET}"
                else
                    ufw deny "$pt" && audit_log "UFW_DENY" "rule=${pt}"
                fi
                pause_return ;;
            4)
                ufw status numbered
                local num="" rule_line="" cur_ssh_p
                cur_ssh_p=$(get_current_ssh_port)
                read -r -p "输入删除编号 (直接回车取消): " num
                [[ -z "$num" ]] && continue
                if [[ "$num" =~ ^[1-9][0-9]*$ ]]; then
                    rule_line=$(LC_ALL=C ufw status numbered 2>/dev/null | grep -E "^\[[[:space:]]*${num}\]" || true)
                    if [[ -z "$rule_line" ]]; then
                        echo -e "${RED}未找到编号为 ${num} 的规则！${RESET}"
                        pause_return
                        continue
                    fi
                    echo -e "${BLUE}待删除规则:${RESET} ${WHITE}${rule_line}${RESET}"
                    if echo "$rule_line" | grep -qE "(^|[^0-9])${cur_ssh_p}(/tcp|[^0-9]|$)"; then
                        confirm_danger "高危警告：该规则涉及当前 SSH 端口 (${cur_ssh_p})，误删可能导致失联！" || continue
                    else
                        confirm_action "确认删除以上第 ${num} 号规则？" || continue
                    fi
                    ufw --force delete "$num"
                    audit_log "UFW_DELETE" "num=${num} rule=${rule_line}"
                else
                    echo -e "${RED}编号格式无效！${RESET}"
                fi
                pause_return ;;
            5)
                confirm_danger "即将关闭并彻底卸载 UFW 防火墙，所有入站限制将失效！" || continue
                ufw --force disable
                apt-get purge -y ufw
                audit_log "UFW_UNINSTALL" "ok"
                echo -e "${GREEN}UFW 已卸载。${RESET}"
                pause_return ;;
            0) return ;;
        esac
    done
}

manage_fail2ban() {
    local F2B_DROPIN="/etc/fail2ban/jail.d/99-vps-manager-sshd.local"
    while true; do
        local f2b_status
        if systemctl is-active fail2ban >/dev/null 2>&1; then f2b_status="${GREEN}运行中${RESET}"; else f2b_status="${RED}未安装/未启用${RESET}"; fi
        ui_frame_begin
        ui_frame_header "Fail2Ban 防爆破"
        ui_frame_add " ${BLUE}状态:${RESET} $f2b_status"
        ui_frame_line "-"
        ui_frame_add "  1. 安装并启用 SSH 防爆破 (独立 jail.d，不覆写原配置)"
        ui_frame_add "  2. 修改 SSH 防爆破参数"
        ui_frame_add "  3. 解封 IP 列表"
        ui_frame_add "  4. 彻底卸载 Fail2Ban (高危需确认)"
        ui_frame_add "  0. 返回上一级"
        ui_frame_line "="
        ui_frame_flush
        local act=""
        read -r -p "  选择: " act
        case "$act" in
            1)
                if ! command -v fail2ban-client >/dev/null 2>&1; then
                    if ! apt-get update -y || ! { apt-get "${APT_OPTS[@]}" install -y fail2ban python3-systemd || apt-get "${APT_OPTS[@]}" install -y fail2ban; }; then
                        echo -e "${RED}Fail2Ban 安装失败，已中止操作！${RESET}"
                        pause_return
                        continue
                    fi
                fi
                local CURRENT_SSH_PORT f2b_backend="auto"
                CURRENT_SSH_PORT=$(get_current_ssh_port)
                if systemctl is-active --quiet systemd-journald 2>/dev/null && python3 -c "import systemd.journal" >/dev/null 2>&1; then
                    f2b_backend="systemd"
                fi

                local USER_IP="" ignore_list="127.0.0.1/8 ::1"
                if [[ -n "${SSH_CLIENT:-}" ]]; then
                    USER_IP=$(echo "${SSH_CLIENT:-}" | awk '{print $1}')
                elif [[ -n "${SSH_CONNECTION:-}" ]]; then
                    USER_IP=$(echo "${SSH_CONNECTION:-}" | awk '{print $1}')
                else
                    USER_IP=$(who -m 2>/dev/null | sed -n 's/.*(\([^)]*\)).*/\1/p' | head -n 1 || true)
                fi
                USER_IP="${USER_IP#::ffff:}"
                if is_valid_ip "$USER_IP"; then
                    ignore_list="${ignore_list} ${USER_IP}"
                fi

                mkdir -p /etc/fail2ban/jail.d
                cat > "$F2B_DROPIN" <<EOF
[sshd]
enabled = true
port = ${CURRENT_SSH_PORT}
filter = sshd
backend = ${f2b_backend}
ignoreip = ${ignore_list}
maxretry = 5
findtime = 600
bantime = 3600
EOF
                systemctl enable fail2ban >/dev/null 2>&1
                systemctl restart fail2ban
                if systemctl is-active --quiet fail2ban; then
                    audit_log "F2B_ENABLE" "port=${CURRENT_SSH_PORT} backend=${f2b_backend}"
                    echo -e "${GREEN}Fail2Ban 已启用 (Drop-in: ${F2B_DROPIN}, backend=${f2b_backend})！${RESET}"
                else
                    echo -e "${RED}Fail2Ban 启动异常，请使用 journalctl -u fail2ban 排查。${RESET}"
                fi
                pause_return ;;
            2)
                local target_f2b="$F2B_DROPIN"
                [[ ! -f "$target_f2b" && -f /etc/fail2ban/jail.local ]] && target_f2b="/etc/fail2ban/jail.local"
                if [[ -f "$target_f2b" ]]; then
                    local nm="" nb=""
                    read -r -p "新最大容错次数 (例 5): " nm
                    read -r -p "新封禁时长(秒，例 3600): " nb
                    [[ "$nm" =~ ^[1-9][0-9]*$ ]] && update_fail2ban_sshd_option "maxretry" "$nm" "$target_f2b"
                    [[ "$nb" =~ ^[1-9][0-9]*$ ]] && update_fail2ban_sshd_option "bantime" "$nb" "$target_f2b"
                    systemctl restart fail2ban && audit_log "F2B_UPDATE" "maxretry=${nm:-keep} bantime=${nb:-keep}"
                    echo -e "${GREEN}已更新 [sshd] 防爆破参数！${RESET}"
                else
                    echo -e "${RED}请先执行选项 1 初始化 Fail2Ban！${RESET}"
                fi
                pause_return ;;
            3)
                if command -v fail2ban-client >/dev/null 2>&1 && systemctl is-active --quiet fail2ban; then
                    fail2ban-client status sshd || true
                    local ip=""
                    read -r -p "输入解封 IP(直接回车退出): " ip
                    if [[ -n "$ip" ]] && is_valid_ip "$ip"; then
                        fail2ban-client set sshd unbanip "$ip"
                        audit_log "F2B_UNBAN" "ip=${ip}"
                    elif [[ -n "$ip" ]]; then
                        echo -e "${RED}IP 格式无效！${RESET}"
                    fi
                else
                    echo -e "${RED}Fail2Ban 未安装或未运行！${RESET}"
                fi
                pause_return ;;
            4)
                confirm_danger "即将卸载 Fail2Ban 并删除托管配置！" || continue
                systemctl stop fail2ban >/dev/null 2>&1 || true
                apt-get purge -y fail2ban
                rm -f "$F2B_DROPIN"
                audit_log "F2B_UNINSTALL" "ok"
                echo -e "${GREEN}Fail2Ban 已卸载。${RESET}"
                pause_return ;;
            0) return ;;
        esac
    done
}

select_ssh_target_user() {
    local default_user="root"
    if [[ -n "${SUDO_USER:-}" && "${SUDO_USER:-}" != "root" ]] && id "${SUDO_USER}" >/dev/null 2>&1; then
        default_user="${SUDO_USER}"
    fi
    local target_u=""
    printf '%s' "请输入要配置密钥的用户名 [默认 ${default_user}]: " >&2
    read -r target_u
    target_u="${target_u:-$default_user}"
    if ! id "$target_u" >/dev/null 2>&1; then
        echo ""
        return 1
    fi
    echo "$target_u"
}

get_user_home_dir() {
    getent passwd "$1" 2>/dev/null | cut -d: -f6
}

manage_ssh() {
    while true; do
        local CURRENT_SSH_PORT
        CURRENT_SSH_PORT=$(get_current_ssh_port)
        ui_frame_begin
        ui_frame_header "SSH 安全配置"
        ui_frame_add " ${BLUE}当前端口:${RESET} ${WHITE}${CURRENT_SSH_PORT}${RESET}"
        ui_frame_line "-"
        ui_frame_add "  1. 修改登录端口 (双端口过渡 + Banner 握手验证)"
        ui_frame_add "  2. 生成 ED25519 密钥对 (建议本地生成后导入)"
        ui_frame_add "  3. 导入已有公钥 (推荐)"
        ui_frame_add "  4. 彻底禁用密码登录 (含公钥校验与自动回滚)"
        ui_frame_add "  0. 返回上一级"
        ui_frame_line "="
        ui_frame_flush
        local act=""
        read -r -p "  选择: " act
        case "$act" in
            1)
                local new_port=""
                read -r -p "新端口 (1024-65535): " new_port
                if [[ "$new_port" =~ ^[0-9]+$ && "$new_port" -ge 1024 && "$new_port" -le 65535 ]]; then
                    if ss -tuln | grep -qE ":${new_port}[[:space:]]" && [[ "$new_port" != "$CURRENT_SSH_PORT" ]]; then
                        echo -e "${RED}错误：端口 ${new_port} 已被其他服务占用！${RESET}"
                    else
                        local bak_dir
                        bak_dir=$(mktemp -d)
                        cp -a /etc/ssh/sshd_config "${bak_dir}/sshd_config"
                        [[ -d /etc/ssh/sshd_config.d ]] && cp -a /etc/ssh/sshd_config.d "${bak_dir}/sshd_config.d"
                        [[ -f /etc/systemd/system/ssh.socket.d/override.conf ]] && cp -a /etc/systemd/system/ssh.socket.d/override.conf "${bak_dir}/ssh_socket_override.conf"

                        local ufw_managed=0 new_ssh_cidr="" old_restricted=0
                        if is_ufw_active; then
                            if LC_ALL=C ufw status 2>/dev/null | grep -E "^${CURRENT_SSH_PORT}(/tcp)?[[:space:]]+ALLOW" | grep -qv "Anywhere"; then
                                old_restricted=1
                                echo -e "${YELLOW}检测到原 SSH 端口 (${CURRENT_SSH_PORT}) 在 UFW 中配置了来源网段限制！${RESET}"
                                read -r -p "请输入新端口 ${new_port} 允许的来源 CIDR (如 10.0.0.0/8，留空则对全网放行): " new_ssh_cidr
                                new_ssh_cidr=$(echo "$new_ssh_cidr" | tr -d '[:space:]')
                                if [[ -n "$new_ssh_cidr" ]] && ! is_valid_cidr "$new_ssh_cidr"; then
                                    echo -e "${RED}CIDR 格式无效，已中止修改 SSH 端口！${RESET}"
                                    rm -rf "$bak_dir"
                                    pause_return
                                    continue
                                fi
                            fi
                            if [[ -n "$new_ssh_cidr" ]]; then
                                ufw allow from "$new_ssh_cidr" to any port "$new_port" proto tcp comment 'SSH-Port-New' >/dev/null 2>&1 && ufw_managed=1
                            else
                                if [[ "$old_restricted" -eq 1 ]]; then
                                    if ! confirm_action "未输入网段，确认将新 SSH 端口 ${new_port} 对全网 (Anywhere) 放行吗？"; then
                                        rm -rf "$bak_dir"
                                        continue
                                    fi
                                fi
                                ufw allow "${new_port}/tcp" comment 'SSH-Port-New' >/dev/null 2>&1 && ufw_managed=1
                            fi
                        fi

                        set_sshd_option "Port" "$new_port"
                        apply_ssh_socket_port "$new_port"

                        local switch_ok=0
                        if restart_ssh_service; then
                            sleep 1
                            if sshd -T 2>/dev/null | awk 'tolower($1)=="port"{print $2}' | grep -qx "$new_port" && verify_ssh_banner_local "$new_port"; then
                                switch_ok=1
                            fi
                        fi

                        if [[ "$switch_ok" -eq 1 ]]; then
                            if [[ -f /etc/fail2ban/jail.d/99-vps-manager-sshd.local ]]; then
                                update_fail2ban_sshd_option "port" "$new_port" "/etc/fail2ban/jail.d/99-vps-manager-sshd.local"
                                systemctl restart fail2ban >/dev/null 2>&1 || true
                            elif [[ -f /etc/fail2ban/jail.local ]]; then
                                update_fail2ban_sshd_option "port" "$new_port" "/etc/fail2ban/jail.local"
                                systemctl restart fail2ban >/dev/null 2>&1 || true
                            fi
                            audit_log "SSH_PORT_CHANGE" "old=${CURRENT_SSH_PORT} new=${new_port}"
                            echo -e "${GREEN}SSH 端口已切换为 ${new_port}，本地 Banner 握手验证通过！${RESET}"
                            echo -e "${YELLOW}安全护航：请立即新开一个终端测试 ssh -p ${new_port} 登录成功！${RESET}"
                            if [[ "$new_port" != "$CURRENT_SSH_PORT" && "$ufw_managed" -eq 1 ]]; then
                                if confirm_action "新终端已确认可用新端口 ${new_port} 登录，是否立即关闭旧端口 ${CURRENT_SSH_PORT} 的防火墙放行？"; then
                                    ufw delete allow "${CURRENT_SSH_PORT}/tcp" >/dev/null 2>&1 || true
                                    echo -e "${GREEN}已关闭旧端口 ${CURRENT_SSH_PORT} 的通用放行规则。${RESET}"
                                    if [[ "$old_restricted" -eq 1 ]]; then
                                        echo -e "${YELLOW}提示：旧端口存在来源网段限制规则，请运行 ufw status numbered 按编号清理旧规则。${RESET}"
                                    fi
                                else
                                    echo -e "${CYAN}已保留旧端口 ${CURRENT_SSH_PORT} 放行规则，稍后可手动在 UFW 菜单删除。${RESET}"
                                fi
                            fi
                        else
                            echo -e "${RED}SSH 重启或本地 Banner 握手校验失败！正在全量回滚至原端口 ${CURRENT_SSH_PORT}...${RESET}"
                            cp -a "${bak_dir}/sshd_config" /etc/ssh/sshd_config
                            rm -rf /etc/ssh/sshd_config.d
                            [[ -d "${bak_dir}/sshd_config.d" ]] && cp -a "${bak_dir}/sshd_config.d" /etc/ssh/sshd_config.d
                            if [[ -f "${bak_dir}/ssh_socket_override.conf" ]]; then
                                mkdir -p /etc/systemd/system/ssh.socket.d
                                cp -a "${bak_dir}/ssh_socket_override.conf" /etc/systemd/system/ssh.socket.d/override.conf
                            else
                                rm -f /etc/systemd/system/ssh.socket.d/override.conf
                            fi
                            restart_ssh_service >/dev/null 2>&1 || true
                            if [[ "$new_port" != "$CURRENT_SSH_PORT" && "$ufw_managed" -eq 1 ]]; then
                                if [[ -n "$new_ssh_cidr" ]]; then
                                    ufw delete allow from "$new_ssh_cidr" to any port "$new_port" proto tcp >/dev/null 2>&1 || true
                                else
                                    ufw delete allow "${new_port}/tcp" >/dev/null 2>&1 || true
                                fi
                            fi
                        fi
                        rm -rf "$bak_dir"
                    fi
                else
                    echo -e "${RED}端口输入无效！${RESET}"
                fi
                pause_return ;;
            2)
                local target_u home_d
                target_u=$(select_ssh_target_user) || { echo -e "${RED}用户不存在！${RESET}"; pause_return; continue; }
                home_d=$(get_user_home_dir "$target_u")
                local AUTH_FILE="${home_d}/.ssh/authorized_keys"
                local KEY_PATH="${home_d}/.ssh/vps_ed25519_key"
                mkdir -p "${home_d}/.ssh" && chmod 700 "${home_d}/.ssh"
                rm -f "${KEY_PATH}" "${KEY_PATH}.pub"
                ssh-keygen -t ed25519 -f "${KEY_PATH}" -N "" -q
                append_authorized_key "$AUTH_FILE" "$(cat "${KEY_PATH}.pub")" "$target_u"
                set_sshd_option "PubkeyAuthentication" "yes"
                if ! restart_ssh_service; then
                    echo -e "${RED}SSH 服务重启失败，请运行 sshd -t 检查配置！${RESET}"
                fi
                audit_log "SSH_KEYGEN" "user=${target_u}"
                echo -e "\n${RED}请立即保存以下私钥 (建议仅本地生成密钥对并通过选项 3 导入公钥)：${RESET}\n$(cat "${KEY_PATH}")\n"
                if confirm_action "已保存私钥，是否立即删除服务器上的私钥文件？"; then
                    rm -f "${KEY_PATH}"
                    echo -e "${GREEN}已清理服务器私钥副本。${RESET}"
                fi
                pause_return ;;
            3)
                local target_u home_d pk=""
                target_u=$(select_ssh_target_user) || { echo -e "${RED}用户不存在！${RESET}"; pause_return; continue; }
                home_d=$(get_user_home_dir "$target_u")
                local AUTH_FILE="${home_d}/.ssh/authorized_keys"
                read -r -p "粘贴完整 SSH 公钥: " pk
                local tmp_pk
                tmp_pk=$(mktemp)
                printf '%s\n' "$pk" > "$tmp_pk"
                if [[ -n "$pk" ]] && ssh-keygen -lf "$tmp_pk" >/dev/null 2>&1; then
                    rm -f "$tmp_pk"
                    append_authorized_key "$AUTH_FILE" "$pk" "$target_u"
                    set_sshd_option "PubkeyAuthentication" "yes"
                    if restart_ssh_service; then
                        audit_log "SSH_KEY_IMPORT" "user=${target_u}"
                        echo -e "${GREEN}公钥验证通过并已为用户 ${target_u} 启用！${RESET}"
                    else
                        echo -e "${RED}公钥已写入，但 SSH 服务重启失败，请运行 sshd -t 排查！${RESET}"
                    fi
                else
                    rm -f "$tmp_pk"
                    echo -e "${RED}公钥格式无效 (ssh-keygen -lf 校验失败)！${RESET}"
                fi
                pause_return ;;
            4)
                local target_u home_d
                target_u=$(select_ssh_target_user) || { echo -e "${RED}用户不存在！${RESET}"; pause_return; continue; }
                home_d=$(get_user_home_dir "$target_u")
                local AUTH_FILE="${home_d}/.ssh/authorized_keys"
                if [[ -f "$AUTH_FILE" ]] && grep -qE 'command="echo[[:space:]]+.*Please login as' "$AUTH_FILE" 2>/dev/null; then
                    echo -e "${RED}警告：检测到 ${AUTH_FILE} 中包含云镜像默认拦截公钥 (Please login as ...)！${RESET}"
                fi
                local valid_keys_tmp
                valid_keys_tmp=$(mktemp)
                if [[ -s "$AUTH_FILE" ]]; then
                    grep -vE '^[[:space:]]*(#|$)' "$AUTH_FILE" | grep -vE 'command="echo[[:space:]]+.*Please login as' > "$valid_keys_tmp" || true
                fi
                if [[ ! -s "$valid_keys_tmp" ]] || ! ssh-keygen -lf "$valid_keys_tmp" >/dev/null 2>&1; then
                    rm -f "$valid_keys_tmp"
                    echo -e "${RED}高危拦截：用户 ${target_u} 的 ${AUTH_FILE} 中没有可真实登录的有效 SSH 公钥！${RESET}"
                    pause_return
                    continue
                fi
                rm -f "$valid_keys_tmp"
                if [[ "$target_u" == "root" ]]; then
                    local prl
                    prl=$(sshd -T 2>/dev/null | awk 'tolower($1)=="permitrootlogin"{print $2; exit}' || true)
                    if [[ "$prl" == "no" ]]; then
                        echo -e "${RED}警告：当前 PermitRootLogin 为 no，root 无法登录，请确认你有其他可用 sudo 用户！${RESET}"
                        confirm_action "仍要继续禁用密码登录吗？" || continue
                    fi
                fi

                local bak_dir
                bak_dir=$(mktemp -d)
                cp -a /etc/ssh/sshd_config "${bak_dir}/sshd_config"
                [[ -d /etc/ssh/sshd_config.d ]] && cp -a /etc/ssh/sshd_config.d "${bak_dir}/sshd_config.d"

                set_sshd_option "PubkeyAuthentication" "yes"
                set_sshd_option "PasswordAuthentication" "no"
                set_sshd_option "KbdInteractiveAuthentication" "no"
                if restart_ssh_service; then
                    rm -rf "$bak_dir"
                    audit_log "SSH_DISABLE_PASSWORD" "user_checked=${target_u}"
                    echo -e "${GREEN}已彻底禁用密码与交互认证登录！${RESET}"
                else
                    echo -e "${RED}SSH 配置校验或重启失败，正在自动回滚！${RESET}"
                    cp -a "${bak_dir}/sshd_config" /etc/ssh/sshd_config
                    rm -rf /etc/ssh/sshd_config.d
                    [[ -d "${bak_dir}/sshd_config.d" ]] && cp -a "${bak_dir}/sshd_config.d" /etc/ssh/sshd_config.d
                    restart_ssh_service >/dev/null 2>&1 || true
                    rm -rf "$bak_dir"
                fi
                pause_return ;;
            0) return ;;
        esac
    done
}

menu_security() {
    while true; do
        ui_frame_begin
        ui_frame_header "[4] 综合安全防御"
        ui_frame_add "  1. 独立管理 UFW 防火墙"
        ui_frame_add "  2. 独立管理 Fail2Ban 策略"
        ui_frame_add "  3. 管理 SSH 端口与密钥登录"
        ui_frame_add "  0. 返回主菜单"
        ui_frame_line "="
        ui_frame_flush
        local choice=""
        read -r -p "请选择: " choice
        case "$choice" in
            1) manage_ufw ;;
            2) manage_fail2ban ;;
            3) manage_ssh ;;
            0) return ;;
            *) echo -e "${RED}无效选择${RESET}" && sleep 1 ;;
        esac
    done
}

# ==========================================
# [6] 测试与探针 (生产合规二次确认)
# ==========================================
run_remote_audit_script() {
    local name="$1"
    local url="$2"
    shift 2
    local -a extra_args=("$@")

    ui_clear
    echo -e "${CYAN}--> 即将下载并运行测试脚本 [${name}]${RESET}"
    echo -e "${BLUE}来源:${RESET} ${url}"
    local sec cancel_key=""
    for sec in 3 2 1; do
        printf '\r\033[K%b' "${YELLOW}${sec} 秒后自动开始测试 (按任意键中止并返回)...${RESET}"
        if IFS= read -t 1 -n 1 -s -r cancel_key; then
            echo ""
            echo -e "${YELLOW}已手动中止测试，正在返回...${RESET}"
            sleep 0.5
            return 0
        fi
    done
    echo -e "\n${GREEN}--> 开始下载并执行 [${name}]...${RESET}"

    ensure_pkg_deps "curl:curl" "jq:jq" "wget:wget" "tar:tar" "bc:bc" || { pause_return; return 1; }
    if [[ "$name" == "NodeQuality" || "$name" == "IPQuality" || "$name" == "NetQuality" || "$name" == "TcpQuality" ]]; then
        ensure_pkg_deps "dig:dnsutils" || true
    fi

    local tmp_sc wrap_dir real_jq=""
    tmp_sc=$(mktemp)
    wrap_dir=$(mktemp -d)
    if curl -fsSL --connect-timeout 8 --max-time 25 "$url" -o "$tmp_sc" 2>/dev/null && [[ -s "$tmp_sc" ]]; then
        echo -e "${BLUE}SHA256:${RESET} $(sha256sum "$tmp_sc" | awk '{print $1}')"
        audit_log "REMOTE_TEST_RUN" "name=${name} url=${url}"
        real_jq=$(command -v jq 2>/dev/null || true)
        if [[ -n "$real_jq" ]]; then
            {
                echo '#!/usr/bin/env bash'
                printf 'exec %q "$@" 2>/dev/null\n' "$real_jq"
            } > "${wrap_dir}/jq"
            chmod 755 "${wrap_dir}/jq"
        fi
        trap '' INT
        ( trap - INT; PATH="${wrap_dir}:${PATH}" exec bash "$tmp_sc" "${extra_args[@]+"${extra_args[@]}"}" )
        trap - INT
    else
        echo -e "${RED}下载 ${name} 失败，请检查网络。${RESET}"
    fi
    rm -rf "$tmp_sc" "$wrap_dir"
    pause_return
}

run_backtrace_test() {
    ui_clear
    echo -e "${CYAN}--> 即将运行三网回程极速检测 [backtrace]${RESET}"
    local sec cancel_key=""
    for sec in 3 2 1; do
        printf '\r\033[K%b' "${YELLOW}${sec} 秒后自动开始检测 (按任意键中止并返回)...${RESET}"
        if IFS= read -t 1 -n 1 -s -r cancel_key; then
            echo ""
            echo -e "${YELLOW}已手动中止检测，正在返回...${RESET}"
            sleep 0.5
            return 0
        fi
    done
    echo ""

    if ! command -v backtrace >/dev/null 2>&1; then
        ensure_pkg_deps "curl:curl" "tar:tar" || { pause_return; return 1; }
        local sys_arch bt_arch="amd64" bt_tmp bt_bin=""
        sys_arch=$(uname -m)
        [[ "$sys_arch" == "aarch64" || "$sys_arch" == "arm64" ]] && bt_arch="arm64"
        bt_tmp=$(mktemp -d)
        echo -e "${YELLOW}--> 未检测到 backtrace，正在自动安装 (${bt_arch})...${RESET}"
        if curl -fsSL -A "Mozilla/5.0" --connect-timeout 8 --max-time 25 \
            "https://github.com/zhanghanyun/backtrace/releases/latest/download/backtrace-linux-${bt_arch}.tar.gz" \
            -o "${bt_tmp}/bt.tar.gz" 2>/dev/null && tar -xzf "${bt_tmp}/bt.tar.gz" -C "$bt_tmp" 2>/dev/null; then
            bt_bin=$(find "$bt_tmp" -maxdepth 2 -type f -name "backtrace" | head -n 1 || true)
            [[ -n "$bt_bin" ]] && install -m 755 "$bt_bin" /usr/local/bin/backtrace
        fi
        rm -rf "$bt_tmp"
        if ! command -v backtrace >/dev/null 2>&1; then
            local tmp_bt_sh
            tmp_bt_sh=$(mktemp)
            if curl -fsSL --connect-timeout 8 --max-time 20 "https://raw.githubusercontent.com/zhanghanyun/backtrace/main/install.sh" -o "$tmp_bt_sh" 2>/dev/null && [[ -s "$tmp_bt_sh" ]]; then
                sh "$tmp_bt_sh" || true
            fi
            rm -f "$tmp_bt_sh"
        fi
    fi

    if command -v backtrace >/dev/null 2>&1; then
        audit_log "BACKTRACE_RUN" "ok"
        trap '' INT
        ( trap - INT; exec backtrace )
        trap - INT
    else
        echo -e "${RED}backtrace 安装或运行失败，请检查服务器到 GitHub 的网络！${RESET}"
    fi
    pause_return
}

run_network_tests() {
    while true; do
        ui_frame_begin
        ui_frame_header "[6] 综合测试脚本合集"
        ui_frame_add "  1. NodeQuality 综合节点测试"
        ui_frame_add "  2. IP 质量与欺诈分数查询 (IPQuality)"
        ui_frame_add "  3. 三网网络质量综合体检 (NetQuality)"
        ui_frame_add "  4. 三网回程线路极速检测 (backtrace)"
        ui_frame_add "  5. 流媒体解锁测试 (含 Ins 状态)"
        ui_frame_add "  6. 流媒体解锁测试 (经典版)"
        ui_frame_add "  7. 硬盘测速与性能测试 (Aniverse)"
        ui_frame_add "  8. 综合压测: YABS"
        ui_frame_add "  9. 基础测试: Bench.sh"
        ui_frame_add "  10. TCP 质量与网络深度测试 (TcpQuality)"
        ui_frame_add "  0. 返回上一级"
        ui_frame_line "="
        ui_frame_flush
        local test_choice=""
        read -r -p "请选择测试项 [0-10]: " test_choice

        case "$test_choice" in
            1) run_remote_audit_script "NodeQuality" "https://run.NodeQuality.com" ;;
            2) run_remote_audit_script "IPQuality" "https://Check.Place" "-I" ;;
            3) run_remote_audit_script "NetQuality" "https://Check.Place" "-N" ;;
            4) run_backtrace_test ;;
            5) run_remote_audit_script "UnlockMedia" "https://check.unlock.media" ;;
            6) run_remote_audit_script "RegionRestrictionCheck" "https://github.com/1-stream/RegionRestrictionCheck/raw/main/check.sh" ;;
            7) run_remote_audit_script "Aniverse-A" "https://github.com/Aniverse/A/raw/i/a" ;;
            8) run_remote_audit_script "YABS" "https://yabs.sh" ;;
            9) run_remote_audit_script "Bench.sh" "https://bench.sh" ;;
            10) run_remote_audit_script "TcpQuality" "https://raw.githubusercontent.com/ibsgss/TcpQuality/main/runTcpQuality.sh" ;;
            0) return ;;
            *) echo -e "${RED}无效的选择！${RESET}" && sleep 1 ;;
        esac
    done
}

set_dns() {
    ui_frame_begin
    ui_frame_header "DNS 地址修改工具"
    ui_frame_add "  1. Google DNS (8.8.8.8, 8.8.4.4)"
    ui_frame_add "  2. Cloudflare DNS (1.1.1.1, 1.0.0.1)"
    ui_frame_add "  3. 阿里 DNS (223.5.5.5, 223.6.6.6)"
    ui_frame_add "  4. 腾讯 DNS (119.29.29.29, 119.28.28.28)"
    ui_frame_add "  5. 手动输入自定义 DNS"
    ui_frame_add "  6. 恢复系统原有/默认 DNS 配置"
    ui_frame_add "  0. 返回上一级"
    ui_frame_line "-"
    ui_frame_flush
    local dns_choice=""
    read -r -p "请选择 [0-6]: " dns_choice

    local dns1="" dns2=""
    case "$dns_choice" in
        1) dns1="8.8.8.8"; dns2="8.8.4.4" ;;
        2) dns1="1.1.1.1"; dns2="1.0.0.1" ;;
        3) dns1="223.5.5.5"; dns2="223.6.6.6" ;;
        4) dns1="119.29.29.29"; dns2="119.28.28.28" ;;
        5)
            read -r -p "请输入主 DNS (IPv4/IPv6): " dns1
            read -r -p "请输入备 DNS (可留空): " dns2
            dns1=$(echo "$dns1" | tr -d '[:space:]')
            dns2=$(echo "$dns2" | tr -d '[:space:]')
            if ! is_valid_ip "$dns1"; then
                echo -e "${RED}主 DNS 地址格式无效！${RESET}"
                pause_return
                return
            fi
            if [[ -n "$dns2" ]] && ! is_valid_ip "$dns2"; then
                echo -e "${RED}备 DNS 地址格式无效！${RESET}"
                pause_return
                return
            fi ;;
        6)
            if [[ -f /etc/systemd/resolved.conf.d/99-vps-manager-dns.conf ]]; then
                rm -f /etc/systemd/resolved.conf.d/99-vps-manager-dns.conf
                systemctl restart systemd-resolved 2>/dev/null || true
                echo -e "${GREEN}已移除 systemd-resolved 自定义配置，恢复系统默认 DNS！${RESET}"
            elif [[ -f /etc/resolv.conf.vps_bak ]]; then
                cp -a /etc/resolv.conf.vps_bak /etc/resolv.conf
                echo -e "${GREEN}已还原备份的 /etc/resolv.conf！${RESET}"
            else
                echo -e "${YELLOW}未找到历史备份或 drop-in 配置，保持现状。${RESET}"
            fi
            audit_log "DNS_RESTORE" "ok"
            pause_return
            return ;;
        0) return ;;
        *) echo -e "${RED}无效选择${RESET}"; sleep 1; return ;;
    esac

    if systemctl is-active --quiet systemd-resolved 2>/dev/null; then
        mkdir -p /etc/systemd/resolved.conf.d
        cat > /etc/systemd/resolved.conf.d/99-vps-manager-dns.conf <<EOF
[Resolve]
DNS=${dns1}${dns2:+ ${dns2}}
EOF
        if systemctl restart systemd-resolved >/dev/null 2>&1; then
            audit_log "DNS_SET" "mode=systemd-resolved dns=${dns1},${dns2}"
            echo -e "${GREEN}已通过 systemd-resolved drop-in 更新 DNS，未破坏 /etc/resolv.conf 软链接！${RESET}"
            resolvectl status 2>/dev/null | head -n 15 || true
        else
            echo -e "${RED}systemd-resolved 重启失败，请运行 journalctl -u systemd-resolved 检查！${RESET}"
        fi
    else
        [[ ! -f /etc/resolv.conf.vps_bak ]] && cp -a /etc/resolv.conf /etc/resolv.conf.vps_bak 2>/dev/null || true
        local tmp_res
        tmp_res=$(mktemp)
        printf 'nameserver %s\n' "$dns1" > "$tmp_res"
        [[ -n "$dns2" ]] && printf 'nameserver %s\n' "$dns2" >> "$tmp_res"
        atomic_replace_file "$tmp_res" /etc/resolv.conf 644
        audit_log "DNS_SET" "mode=resolv.conf dns=${dns1},${dns2}"
        echo -e "${GREEN}DNS 配置已更新！${RESET}"
        cat /etc/resolv.conf
    fi
    pause_return
}

# ==========================================
# [3] 实用工具箱
# ==========================================
ensure_nexttrace() {
    if command -v nexttrace >/dev/null 2>&1; then
        return 0
    fi
    ensure_pkg_deps "curl:curl" "tar:tar" || return 1
    echo -e "${YELLOW}--> 未检测到 nexttrace，正在自动安装...${RESET}"
    local tmp_nt
    tmp_nt=$(mktemp)
    if curl -fsSL --connect-timeout 8 --max-time 25 https://nxtrace.org/nt -o "$tmp_nt" 2>/dev/null && [[ -s "$tmp_nt" ]]; then
        bash "$tmp_nt" || true
    fi
    rm -f "$tmp_nt"
    if command -v nexttrace >/dev/null 2>&1; then
        audit_log "AUTO_INSTALL_NEXTTRACE" "ok"
        echo -e "${GREEN}nexttrace 安装完成！${RESET}"
        return 0
    fi
    echo -e "${RED}nexttrace 自动安装失败，请检查网络！${RESET}"
    return 1
}

manage_tools() {
    while true; do
        ui_frame_begin
        ui_frame_header "[3] 实用工具箱"
        ui_frame_add "  1. 测速节点: iperf3 (自定义端口/即开即关)"
        ui_frame_add "  2. 简易面板: Docker SpeedTest (端口 2333)"
        ui_frame_add "  3. 网络测速: Speedtest (Ookla / LibreSpeed)"
        ui_frame_add "  4. 动态域名: Cloudflare DDNS (双栈支持/安全凭据分离)"
        ui_frame_add "  5. 路由追踪: nexttrace (一键三网 TCP/ICMP 回程)"
        ui_frame_add "  6. 路由监测: mtr"
        ui_frame_add "  7. 修改系统 DNS 地址"
        ui_frame_add "  8. 端口检测: TCPing"
        ui_frame_add "  9. 路由追踪: e-BestTrace"
        ui_frame_add "  10. 流量监控: e-Traffic"
        ui_frame_add "  11. 网络测速: Cloudflare 测速"
        ui_frame_add "  0. 返回主菜单"
        ui_frame_line "="
        ui_frame_flush
        local tool_choice=""
        read -r -p "请选择操作 [0-11]: " tool_choice

        case "$tool_choice" in
            1)
                ui_frame_begin
                ui_frame_header "iperf3 测速服务端"
                ui_frame_add "  1. 开启测速模式 (测试完自动关闭)"
                ui_frame_add "  2. 彻底卸载 iperf3"
                ui_frame_add "  0. 返回上一级"
                ui_frame_line "-"
                ui_frame_flush
                local ip_ch=""
                read -r -p "请选择: " ip_ch
                if [[ "$ip_ch" == "1" ]]; then
                    if ! command -v iperf3 >/dev/null 2>&1; then
                        apt-get update -y && apt-get "${APT_OPTS[@]}" install -y iperf3
                    fi
                    local iperf_port=""
                    read -r -p "请输入开放端口 (默认 5201): " iperf_port
                    [[ -z "$iperf_port" ]] && iperf_port=5201
                    if ! is_valid_port "$iperf_port"; then
                        echo -e "${RED}端口无效！${RESET}"
                        pause_return
                        continue
                    fi

                    local ufw_opened_tcp=0 ufw_opened_udp=0
                    if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -qi "active"; then
                        if ! LC_ALL=C ufw status | grep -qE "^${iperf_port}/tcp[[:space:]]+ALLOW"; then
                            ufw allow "${iperf_port}/tcp" comment 'Temp-iperf3' >/dev/null 2>&1 && ufw_opened_tcp=1
                        fi
                        if ! LC_ALL=C ufw status | grep -qE "^${iperf_port}/udp[[:space:]]+ALLOW"; then
                            ufw allow "${iperf_port}/udp" comment 'Temp-iperf3' >/dev/null 2>&1 && ufw_opened_udp=1
                        fi
                    fi

                    iperf3 -s -p "$iperf_port" &
                    local IPERF_PID=$!
                    local iperf_stop=0
                    cleanup_iperf3() {
                        iperf_stop=1
                        kill "$IPERF_PID" >/dev/null 2>&1 || true
                        wait "$IPERF_PID" 2>/dev/null || true
                        if [[ "$ufw_opened_tcp" -eq 1 ]]; then
                            ufw delete allow "${iperf_port}/tcp" >/dev/null 2>&1 || true
                            ufw_opened_tcp=0
                        fi
                        if [[ "$ufw_opened_udp" -eq 1 ]]; then
                            ufw delete allow "${iperf_port}/udp" >/dev/null 2>&1 || true
                            ufw_opened_udp=0
                        fi
                    }
                    trap cleanup_iperf3 INT TERM HUP EXIT

                    ui_clear
                    echo -e "${GREEN}iperf3 服务端已启动！客户端: iperf3 -c ${PUBLIC_IPV4} -p ${iperf_port}${RESET}"
                    echo -e "${CYAN}输入 [q] / [0] 或按 [Ctrl+C] 停止并回收临时规则...${RESET}"
                    while [[ "$iperf_stop" -eq 0 ]]; do
                        kill -0 "$IPERF_PID" 2>/dev/null || break
                        local input=""
                        if read -t 1 -n 1 -r input; then
                            [[ "$input" == "q" || "$input" == "0" ]] && break
                        fi
                    done
                    cleanup_iperf3
                    trap - INT TERM HUP EXIT
                    echo -e "\n${GREEN}iperf3 已停止，临时防火墙规则已精准回收。${RESET}"
                elif [[ "$ip_ch" == "2" ]]; then
                    confirm_action "确认彻底卸载 iperf3 吗？" || continue
                    pkill iperf3 >/dev/null 2>&1 || true
                    apt-get -y purge iperf3
                    echo -e "${GREEN}已卸载 iperf3。${RESET}"
                else
                    continue
                fi
                pause_return ;;

            2)
                local dk_ch=""
                read -r -p "1.部署 2.卸载 : " dk_ch
                if [[ "$dk_ch" == "1" ]]; then
                    if ! command -v docker >/dev/null 2>&1; then
                        echo -e "${RED}请先在主菜单 [7 -> 1] 安全部署 Docker 引擎！${RESET}"
                        pause_return
                        continue
                    fi
                    docker rm -f SpeedTest >/dev/null 2>&1 || true
                    if docker run -idt --restart unless-stopped --name SpeedTest -p 2333:80 langren1353/speedtest; then
                        if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -qi "active"; then
                            ufw allow 2333/tcp comment 'Docker-SpeedTest' >/dev/null 2>&1 || true
                        fi
                        audit_log "DOCKER_SPEEDTEST" "deployed"
                        echo -e "${GREEN}部署成功！面板: http://${PUBLIC_IPV4}:2333${RESET}"
                    fi
                elif [[ "$dk_ch" == "2" ]]; then
                    docker rm -f SpeedTest >/dev/null 2>&1 || true
                    if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -qi "active"; then
                        ufw delete allow 2333/tcp >/dev/null 2>&1 || true
                    fi
                    echo -e "${GREEN}SpeedTest 容器已卸载。${RESET}"
                fi
                pause_return ;;

            3)
                ui_frame_begin
                ui_frame_header "Speedtest 绿色免安装版 (安全模式)"
                ui_frame_add "  1. 立即运行测试 (IPv4 出口)"
                ui_frame_add "  2. 强制使用 IPv6 运行测试"
                ui_frame_add "  3. 清理临时测速文件"
                ui_frame_add "  0. 返回上一级"
                ui_frame_line "-"
                ui_frame_flush
                local sp_ch=""
                read -r -p "请选择: " sp_ch
                if [[ "$sp_ch" == "1" || "$sp_ch" == "2" ]]; then
                    ensure_pkg_deps "curl:curl" "tar:tar" || { pause_return; continue; }
                    local sp_dir sp_interrupted=0
                    sp_dir=$(mktemp -d)

                    local sys_arch dl_url ls_arch="amd64" ls_flag="-4"
                    sys_arch=$(uname -m)
                    if [[ "$sys_arch" == "aarch64" || "$sys_arch" == "arm64" ]]; then
                        dl_url="https://install.speedtest.net/app/cli/ookla-speedtest-1.2.0-linux-aarch64.tgz"
                        ls_arch="arm64"
                    else
                        dl_url="https://install.speedtest.net/app/cli/ookla-speedtest-1.2.0-linux-x86_64.tgz"
                    fi

                    local -a ookla_bind=()
                    if [[ "$sp_ch" == "1" ]]; then
                        local v4_src
                        v4_src=$(ip -4 route get 1.1.1.1 2>/dev/null | grep -oP 'src \K\S+' | head -n 1 || true)
                        [[ -n "$v4_src" ]] && ookla_bind=(-i "$v4_src")
                        ls_flag="-4"
                    else
                        local v6_src
                        v6_src=$(ip -6 route get 2606:4700:4700::1111 2>/dev/null | grep -oP 'src \K\S+' | head -n 1 || true)
                        if [[ -z "$v6_src" ]]; then
                            echo -e "${RED}未检测到可用的 IPv6 路由出口！${RESET}"
                            rm -rf "$sp_dir"
                            pause_return
                            continue
                        fi
                        ookla_bind=(-i "$v6_src")
                        ls_flag="-6"
                    fi

                    local official_ok=0
                    echo -e "${YELLOW}--> 正在运行 Ookla 官方测速...${RESET}"
                    if curl -fsSL --connect-timeout 8 --max-time 25 "$dl_url" -o "${sp_dir}/st.tgz" 2>/dev/null && \
                       tar -xzf "${sp_dir}/st.tgz" -C "$sp_dir" 2>/dev/null && \
                       [[ -x "${sp_dir}/speedtest" ]]; then
                        trap 'sp_interrupted=1' INT
                        ( trap - INT; exec "${sp_dir}/speedtest" --accept-license --accept-gdpr "${ookla_bind[@]+"${ookla_bind[@]}"}" ) && official_ok=1
                        trap - INT
                    fi

                    if [[ "$official_ok" -eq 0 && "$sp_interrupted" -eq 0 ]]; then
                        echo -e "${YELLOW}--> Ookla 不可用或受限，切换至 LibreSpeed 官方测速核心...${RESET}"
                        local ls_ver
                        ls_ver=$(get_github_latest_tag "librespeed/speedtest-cli" | sed 's/^v//')
                        [[ -z "$ls_ver" ]] && ls_ver="1.0.11"
                        local ls_url="https://github.com/librespeed/speedtest-cli/releases/download/v${ls_ver}/librespeed-cli_${ls_ver}_linux_${ls_arch}.tar.gz"
                        if curl -fsSL "$ls_url" | tar xz -C "$sp_dir" >/dev/null 2>&1 && [[ -f "${sp_dir}/librespeed-cli" ]]; then
                            chmod +x "${sp_dir}/librespeed-cli"
                            trap '' INT
                            ( trap - INT; exec "${sp_dir}/librespeed-cli" "$ls_flag" )
                            trap - INT
                        else
                            echo -e "${RED}LibreSpeed 核心拉取失败。${RESET}"
                        fi
                    fi

                    rm -rf "$sp_dir"
                elif [[ "$sp_ch" == "3" ]]; then
                    rm -rf /root/.vps_speedtest
                    echo -e "${GREEN}已清理。${RESET}"
                else
                    continue
                fi
                pause_return ;;

            4)
                ui_frame_begin
                ui_frame_header "Cloudflare DDNS 管理 (双栈安全版)"
                ui_frame_add "  1. 部署/更新 DDNS (凭据分离 / 支持 A 与 AAAA)"
                ui_frame_add "  2. 立即手动强制同步"
                ui_frame_add "  3. 彻底卸载 DDNS"
                ui_frame_add "  0. 返回上一级"
                ui_frame_line "-"
                ui_frame_flush
                local ddns_ch=""
                read -r -p "请选择: " ddns_ch
                if [[ "$ddns_ch" == "1" ]]; then
                    apt-get update -y >/dev/null 2>&1 && apt-get "${APT_OPTS[@]}" install -y curl jq cron >/dev/null 2>&1
                    systemctl enable --now cron >/dev/null 2>&1 || true

                    local cf_key="" cf_user="" cf_zone="" cf_host="" cf_type="A"
                    read -r -p "API 密钥 (API Token 或 Global Key): " cf_key
                    read -r -p "CF 邮箱 (API Token 可留空，Global Key 必填): " cf_user
                    read -r -p "根域名 (例 example.com): " cf_zone
                    read -r -p "完整子域名 (例 node.example.com): " cf_host
                    read -r -p "记录类型 [A=IPv4 / AAAA=IPv6，默认 A]: " cf_type

                    cf_key=$(echo "$cf_key" | tr -d ' <>\r\n')
                    cf_user=$(echo "$cf_user" | tr -d ' \r\n')
                    cf_zone=$(echo "$cf_zone" | tr -d ' \r\n')
                    cf_host=$(echo "$cf_host" | tr -d ' \r\n')
                    cf_type=$(echo "${cf_type:-A}" | tr '[:lower:]' '[:upper:]' | tr -d '[:space:]')
                    [[ "$cf_type" != "A" && "$cf_type" != "AAAA" ]] && cf_type="A"

                    if [[ "$cf_key" =~ ^[0-9a-f]{37}$ && -z "$cf_user" ]]; then
                        echo -e "${RED}37 位 Global API Key 必须填写邮箱！${RESET}"
                    elif [[ -n "$cf_key" ]] && is_valid_domain "$cf_zone" && is_valid_domain "$cf_host"; then
                        mkdir -p /etc/vps-manager
                        chmod 700 /etc/vps-manager
                        {
                            printf 'CFKEY=%q\n' "$cf_key"
                            printf 'CFUSER=%q\n' "$cf_user"
                            printf 'CFZONE_NAME=%q\n' "$cf_zone"
                            printf 'CFRECORD_NAME=%q\n' "$cf_host"
                            printf 'CFRECORD_TYPE=%q\n' "$cf_type"
                        } > /etc/vps-manager/cf-ddns.env
                        chmod 600 /etc/vps-manager/cf-ddns.env

                        cat > /usr/local/sbin/cf-ddns.sh <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"
ENV_FILE="/etc/vps-manager/cf-ddns.env"
[[ -f "$ENV_FILE" ]] || { echo "Missing $ENV_FILE"; exit 1; }
# shellcheck disable=SC1090
source "$ENV_FILE"

if command -v flock >/dev/null 2>&1; then
    exec 201>"/var/lock/cf-ddns.lock"
    flock -n 201 || exit 0
fi

IP_FILE="/var/lib/vps-manager/cf_last_${CFRECORD_TYPE}_${CFRECORD_NAME}"
LOG_DDNS="/var/log/cf-ddns.log"
mkdir -p /var/lib/vps-manager /var/log

log_ddns_err() {
    local msg="$1"
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$msg" >> "$LOG_DDNS" 2>/dev/null || true
    if [[ -f "$LOG_DDNS" ]] && (( $(wc -l < "$LOG_DDNS" 2>/dev/null || echo 0) > 200 )); then
        tail -n 100 "$LOG_DDNS" > "${LOG_DDNS}.tmp" && mv -f "${LOG_DDNS}.tmp" "$LOG_DDNS"
    fi
}

WAN_IP=""
if [[ "$CFRECORD_TYPE" == "AAAA" ]]; then
    for url in "https://api-ipv6.ip.sb/ip" "https://v6.ident.me" "https://ipv6.icanhazip.com"; do
        ip=$(curl -s6fL -A "Mozilla/5.0" --connect-timeout 5 -m 8 "$url" 2>/dev/null | tr -d '\r\n ')
        if [[ "$ip" == *:* && "$ip" =~ ^[0-9a-fA-F:]+$ ]]; then WAN_IP="$ip"; break; fi
    done
else
    for url in "https://api-ipv4.ip.sb/ip" "https://api.ipify.org" "https://ipv4.icanhazip.com"; do
        ip=$(curl -s4fL -A "Mozilla/5.0" --connect-timeout 5 -m 8 "$url" 2>/dev/null | tr -d '\r\n ')
        if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then WAN_IP="$ip"; break; fi
    done
fi

if [[ -z "$WAN_IP" ]]; then
    echo "[错误] 无法获取公网 IP ($CFRECORD_TYPE)"
    log_ddns_err "无法获取公网 IP (${CFRECORD_TYPE})"
    exit 1
fi

if [[ "${1:-}" != "-f" && -f "$IP_FILE" ]] && [[ "$WAN_IP" == "$(cat "$IP_FILE" 2>/dev/null)" ]]; then
    echo "[跳过] IP 未变动 ($WAN_IP)"
    exit 0
fi

if [[ "$CFKEY" =~ ^[0-9a-f]{37}$ && -n "$CFUSER" ]]; then
    AUTH_HEADERS=(-H "X-Auth-Email: $CFUSER" -H "X-Auth-Key: $CFKEY")
else
    AUTH_HEADERS=(-H "Authorization: Bearer $CFKEY")
fi

ZONE_RESP=$(curl -s --connect-timeout 5 -m 10 -X GET "https://api.cloudflare.com/client/v4/zones?name=${CFZONE_NAME}" "${AUTH_HEADERS[@]}" -H "Content-Type: application/json")
ZONE_ID=$(echo "$ZONE_RESP" | jq -r '.result[0].id // empty' 2>/dev/null || true)
if [[ -z "$ZONE_ID" ]]; then
    echo "[错误] 获取 Zone ID 失败"
    log_ddns_err "获取 Zone ID 失败 (${CFZONE_NAME})"
    exit 1
fi

REC_RESP=$(curl -s --connect-timeout 5 -m 10 -X GET "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records?type=${CFRECORD_TYPE}&name=${CFRECORD_NAME}" "${AUTH_HEADERS[@]}" -H "Content-Type: application/json")
RECORD_ID=$(echo "$REC_RESP" | jq -r '.result[0].id // empty' 2>/dev/null || true)

if [[ -z "$RECORD_ID" ]]; then
    PAYLOAD=$(jq -n --arg t "$CFRECORD_TYPE" --arg n "$CFRECORD_NAME" --arg c "$WAN_IP" '{type:$t, name:$n, content:$c, ttl:120, proxied:false}')
    UPDATE_RESP=$(curl -s --connect-timeout 5 -m 10 -X POST "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records" "${AUTH_HEADERS[@]}" -H "Content-Type: application/json" --data "$PAYLOAD")
else
    CUR_TTL=$(echo "$REC_RESP" | jq -r '.result[0].ttl // 120' 2>/dev/null || echo 120)
    CUR_PROXIED=$(echo "$REC_RESP" | jq -r '.result[0].proxied // false' 2>/dev/null || echo false)
    [[ "$CUR_TTL" =~ ^[0-9]+$ ]] || CUR_TTL=120
    [[ "$CUR_PROXIED" == "true" || "$CUR_PROXIED" == "false" ]] || CUR_PROXIED=false
    PAYLOAD=$(jq -n --arg t "$CFRECORD_TYPE" --arg n "$CFRECORD_NAME" --arg c "$WAN_IP" --argjson ttl "$CUR_TTL" --argjson px "$CUR_PROXIED" '{type:$t, name:$n, content:$c, ttl:$ttl, proxied:$px}')
    UPDATE_RESP=$(curl -s --connect-timeout 5 -m 10 -X PUT "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records/${RECORD_ID}" "${AUTH_HEADERS[@]}" -H "Content-Type: application/json" --data "$PAYLOAD")
fi

if [[ "$(echo "$UPDATE_RESP" | jq -r '.success // false' 2>/dev/null)" == "true" ]]; then
    echo "$WAN_IP" > "$IP_FILE"
    echo "[成功] DDNS 已同步: ${CFRECORD_NAME} (${CFRECORD_TYPE}) -> ${WAN_IP}"
else
    ERR_DETAIL=$(echo "$UPDATE_RESP" | jq -c '.errors // .' 2>/dev/null || echo "$UPDATE_RESP")
    echo "[失败] ${ERR_DETAIL}"
    log_ddns_err "同步失败 (${CFRECORD_NAME}): ${ERR_DETAIL}"
    exit 1
fi
EOF
                        chmod 700 /usr/local/sbin/cf-ddns.sh
                        if /usr/local/sbin/cf-ddns.sh -f; then
                            (crontab -l 2>/dev/null | grep -v "cf-ddns.sh" | grep -v "cf-v4-ddns.sh"; echo "*/2 * * * * /usr/local/sbin/cf-ddns.sh >/dev/null 2>&1") | crontab -
                            audit_log "DDNS_DEPLOY" "host=${cf_host} type=${cf_type}"
                            echo -e "${GREEN}DDNS 部署完成！(失败日志将记录至 /var/log/cf-ddns.log)${RESET}"
                        fi
                    else
                        echo -e "${RED}域名格式或密钥不完整！${RESET}"
                    fi
                elif [[ "$ddns_ch" == "2" ]]; then
                    [[ -x /usr/local/sbin/cf-ddns.sh ]] && /usr/local/sbin/cf-ddns.sh -f || echo -e "${RED}尚未部署 DDNS。${RESET}"
                elif [[ "$ddns_ch" == "3" ]]; then
                    local remain_cron
                    remain_cron=$(crontab -l 2>/dev/null | grep -v "cf-ddns.sh" | grep -v "cf-v4-ddns.sh" || true)
                    if [[ -n "$remain_cron" ]]; then echo "$remain_cron" | crontab -; else crontab -r 2>/dev/null || true; fi
                    rm -f /usr/local/sbin/cf-ddns.sh /etc/vps-manager/cf-ddns.env /var/lib/vps-manager/cf_last_* /var/lib/cf_last_* /var/log/cf-ddns.log /root/cf-v4-ddns.sh /root/.cf-id* /root/.cf-wan* /root/.cf_last_ipv4* 2>/dev/null || true
                    audit_log "DDNS_UNINSTALL" "ok"
                    echo -e "${GREEN}DDNS 已彻底清理。${RESET}"
                else
                    continue
                fi
                pause_return ;;

            5)
                ui_frame_begin
                ui_frame_header "NextTrace 智能路由追踪"
                ui_frame_add "  1. 一键三网 TCP 回程 (nexttrace -T --fast-trace)"
                ui_frame_add "  2. 一键三网 ICMP 回程追踪 (nexttrace --fast-trace)"
                ui_frame_add "  3. 自定义目标路由追踪 (IP / 域名)"
                ui_frame_add "  4. 彻底卸载 NextTrace"
                ui_frame_add "  0. 返回"
                ui_frame_line "-"
                ui_frame_flush
                local nt_ch=""
                read -r -p "请选择 [0-4]: " nt_ch
                case "$nt_ch" in
                    1)
                        ensure_nexttrace || { pause_return; continue; }
                        nexttrace -T --fast-trace
                        pause_return ;;
                    2)
                        ensure_nexttrace || { pause_return; continue; }
                        nexttrace --fast-trace
                        pause_return ;;
                    3)
                        ensure_nexttrace || { pause_return; continue; }
                        local nt_target=""
                        read -r -p "请输入追踪目标 (IP/域名, 默认 8.8.8.8): " nt_target
                        nt_target=$(echo "$nt_target" | tr -d '[:space:]')
                        [[ -z "$nt_target" ]] && nt_target="8.8.8.8"
                        if [[ "$nt_target" == -* ]]; then
                            echo -e "${RED}目标格式无效！${RESET}"
                            pause_return; continue
                        fi
                        nexttrace -- "$nt_target"
                        pause_return ;;
                    4)
                        local nt_bin
                        nt_bin=$(command -v nexttrace 2>/dev/null || true)
                        rm -f ${nt_bin:+"$nt_bin"} /usr/local/bin/nexttrace /usr/bin/nexttrace
                        echo -e "${GREEN}已卸载 NextTrace。${RESET}"
                        pause_return ;;
                    *) ;;
                esac ;;

            6)
                ui_frame_begin
                ui_frame_header "MTR 路由监控"
                ui_frame_add "  1. 运行监控测试"
                ui_frame_add "  2. 彻底卸载 MTR"
                ui_frame_add "  0. 返回"
                ui_frame_flush
                local mtr_ch=""
                read -r -p "请选择: " mtr_ch
                if [[ "$mtr_ch" == "1" ]]; then
                    if ! command -v mtr >/dev/null 2>&1; then
                        apt-get update -y && apt-get "${APT_OPTS[@]}" install -y mtr
                    fi
                    local mtr_target=""
                    read -r -p "请输入监测目标 (默认 8.8.8.8): " mtr_target
                    mtr_target=$(echo "$mtr_target" | tr -d '[:space:]')
                    [[ -z "$mtr_target" ]] && mtr_target="8.8.8.8"
                    if [[ "$mtr_target" == -* ]]; then
                        echo -e "${RED}目标格式无效！${RESET}"
                        pause_return; continue
                    fi
                    mtr -r -c 10 -- "$mtr_target"
                elif [[ "$mtr_ch" == "2" ]]; then
                    confirm_action "确认彻底卸载 MTR 吗？" || continue
                    apt-get purge -y mtr
                    echo -e "${GREEN}已卸载。${RESET}"
                else
                    continue
                fi
                pause_return ;;

            7) set_dns ;;

            8)
                ui_frame_begin
                ui_frame_header "TCPING 端口检测"
                ui_frame_add "  1. 运行端口测试"
                ui_frame_add "  2. 彻底卸载 TCPING"
                ui_frame_add "  0. 返回"
                ui_frame_flush
                local tcping_ch=""
                read -r -p "请选择: " tcping_ch
                if [[ "$tcping_ch" == "1" ]]; then
                    if ! command -v tcping >/dev/null 2>&1; then
                        ensure_pkg_deps "curl:curl" "tar:tar" || { pause_return; continue; }
                        local sys_arch tcp_arch="amd64" tmp_tcp success=0
                        sys_arch=$(uname -m)
                        [[ "$sys_arch" == "aarch64" || "$sys_arch" == "arm64" ]] && tcp_arch="arm64"
                        tmp_tcp=$(mktemp -d)
                        local u found_tcp
                        for u in "https://github.com/pouriyajamshidi/tcping/releases/latest/download/tcping-linux-${tcp_arch}-static.tar.gz" \
                                 "https://github.com/pouriyajamshidi/tcping/releases/latest/download/tcping-linux-${tcp_arch}-dynamic.tar.gz"; do
                            if curl -fsSL -A "Mozilla/5.0" -m 15 "$u" -o "${tmp_tcp}/tcping.tar.gz" 2>/dev/null && tar -xzf "${tmp_tcp}/tcping.tar.gz" -C "$tmp_tcp" 2>/dev/null; then
                                found_tcp=$(find "$tmp_tcp" -maxdepth 2 -type f -name "tcping" | head -n 1 || true)
                                if [[ -n "$found_tcp" ]]; then
                                    install -m 755 "$found_tcp" /usr/local/bin/tcping
                                    /usr/local/bin/tcping -v >/dev/null 2>&1 && { success=1; break; }
                                    rm -f /usr/local/bin/tcping
                                fi
                            fi
                        done
                        rm -rf "$tmp_tcp"
                        if [[ "$success" -eq 0 ]]; then
                            echo -e "${RED}TCPING 下载失败！${RESET}"
                            pause_return
                            continue
                        fi
                    fi
                    local tcp_target="" tcp_port=""
                    read -r -p "请输入监测目标 (默认 8.8.8.8): " tcp_target
                    tcp_target=$(echo "$tcp_target" | tr -d '[:space:]')
                    [[ -z "$tcp_target" ]] && tcp_target="8.8.8.8"
                    if [[ "$tcp_target" == -* ]]; then
                        echo -e "${RED}目标格式无效！${RESET}"
                        pause_return; continue
                    fi
                    read -r -p "请输入监测端口 (默认 443): " tcp_port
                    [[ -z "$tcp_port" ]] && tcp_port=443
                    if ! is_valid_port "$tcp_port"; then
                        echo -e "${RED}端口无效！${RESET}"
                        pause_return
                        continue
                    fi
                    trap '' INT
                    ( trap - INT; exec tcping "$tcp_target" "$tcp_port" )
                    trap - INT
                elif [[ "$tcping_ch" == "2" ]]; then
                    rm -f /usr/local/bin/tcping
                    echo -e "${GREEN}已卸载。${RESET}"
                else
                    continue
                fi
                pause_return ;;

            9) run_remote_audit_script "e-BestTrace" "https://raw.githubusercontent.com/xtonly/e-BestTrace/refs/heads/main/e-BestTrace.sh" ;;
            10) run_remote_audit_script "e-Traffic" "https://raw.githubusercontent.com/xtonly/e-Traffic/refs/heads/main/eTraffic.sh" ;;

            11)
                ui_frame_begin
                ui_frame_header "Cloudflare 测速模块"
                ui_frame_add "  1. 容器无痕运行 CLI 版"
                ui_frame_add "  2. 原生 Bash 下载测速 (100MB)"
                ui_frame_add "  0. 返回"
                ui_frame_flush
                local cfspeed_ch=""
                read -r -p "请选择: " cfspeed_ch
                if [[ "$cfspeed_ch" == "1" ]]; then
                    if ! command -v docker >/dev/null 2>&1; then
                        echo -e "${RED}未检测到 Docker 环境！${RESET}"
                    else
                        trap '' INT
                        ( trap - INT; exec docker run --rm -it --net=host --dns=1.1.1.1 --dns=8.8.8.8 alpine sh -c 'apk add --no-cache curl tar xz >/dev/null 2>&1 && arch=$(uname -m) && if [ "$arch" = "aarch64" ] || [ "$arch" = "arm64" ]; then file="cloudflare-speed-cli-aarch64-unknown-linux-musl.tar.xz"; else file="cloudflare-speed-cli-x86_64-unknown-linux-musl.tar.xz"; fi && mkdir -p cf-cli && curl -fsSL "https://github.com/kavehtehrani/cloudflare-speed-cli/releases/latest/download/$file" | tar xJ -C cf-cli && BIN=$(find cf-cli -type f -name "cloudflare-speed-cli" | head -n 1) && chmod +x "$BIN" && exec "$BIN"' )
                        trap - INT
                    fi
                elif [[ "$cfspeed_ch" == "2" ]]; then
                    local cf_stat
                    if cf_stat=$(curl -f -A "Mozilla/5.0" -H "Referer: https://speed.cloudflare.com/" -# -w "%{speed_download} %{time_total}" -o /dev/null "https://speed.cloudflare.com/__down?bytes=100000000"); then
                        echo "$cf_stat" | awk '{printf "\n平均速度: %.2f MB/s (%.2f Mbps) | 耗时: %.2f s\n", $1/1048576, ($1*8)/1000000, $2}'
                    else
                        echo -e "${RED}测速请求失败。${RESET}"
                    fi
                else
                    continue
                fi
                pause_return ;;

            0) return ;;
            *) echo -e "${RED}无效的选择！${RESET}" && sleep 1 ;;
        esac
    done
}

# ==========================================
# [7] Docker 生产级综合管理
# ==========================================
install_docker_official_apt() {
    local arch codename
    arch=$(dpkg --print-architecture)
    codename="${OS_CODENAME}"
    if [[ -z "$codename" ]]; then
        echo -e "${RED}无法识别系统代号 (VERSION_CODENAME)，中止 APT 安装。${RESET}"
        return 1
    fi
    if ! apt-get update -y || ! apt-get "${APT_OPTS[@]}" install -y ca-certificates curl gnupg; then
        echo -e "${RED}Docker 前置依赖安装失败！${RESET}"
        return 1
    fi
    install -m 0755 -d /etc/apt/keyrings
    if ! curl -fsSL "https://download.docker.com/linux/${OS_ID}/gpg" | gpg --dearmor --yes -o /etc/apt/keyrings/docker.gpg || [[ ! -s /etc/apt/keyrings/docker.gpg ]]; then
        rm -f /etc/apt/keyrings/docker.gpg
        echo -e "${RED}Docker 官方 GPG 密钥下载失败！${RESET}"
        return 1
    fi
    chmod a+r /etc/apt/keyrings/docker.gpg
    echo "deb [arch=${arch} signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/${OS_ID} ${codename} stable" > /etc/apt/sources.list.d/docker.list
    if ! apt-get update -y || ! apt-get "${APT_OPTS[@]}" install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin; then
        rm -f /etc/apt/sources.list.d/docker.list /etc/apt/keyrings/docker.gpg
        apt-get update -y >/dev/null 2>&1 || true
        echo -e "${RED}Docker 官方仓库安装失败，已清理残留源配置！${RESET}"
        return 1
    fi
}

install_docker() {
    while true; do
        ui_frame_begin
        ui_frame_header "Docker 引擎部署与安全维护"
        ui_frame_add "  1. 部署 Docker 引擎 (官方 GPG 签名 APT 仓库)"
        ui_frame_add "  2. 安全升级 Docker 引擎 (保留 daemon.json 与服务配置)"
        ui_frame_add "  3. 彻底卸载 Docker 及清理所有容器数据 (高危需确认)"
        ui_frame_add "  0. 返回上一级"
        ui_frame_line "-"
        ui_frame_flush
        local docker_ch=""
        read -r -p "请选择 [0-3]: " docker_ch

        case "$docker_ch" in
            1)
                if ! command -v docker >/dev/null 2>&1; then
                    if install_docker_official_apt; then
                        systemctl enable --now docker
                        audit_log "DOCKER_INSTALL" "method=official_apt"
                        echo -e "${GREEN}Docker 官方 APT 仓库安装完成！${RESET}"
                    else
                        echo -e "${RED}Docker 官方 APT 安装失败，请检查网络或软件源。${RESET}"
                    fi
                else
                    echo -e "${GREEN}Docker 已安装。如需升级请使用选项 2。${RESET}"
                fi
                pause_return ;;
            2)
                if command -v docker >/dev/null 2>&1; then
                    confirm_action "确认升级 Docker 引擎吗 (保留现有 /etc/docker/daemon.json 与 systemd override)？" || continue
                    apt-get update -y && apt-get "${APT_OPTS[@]}" install -y --only-upgrade docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
                    if systemctl restart docker >/dev/null 2>&1; then
                        audit_log "DOCKER_UPGRADE" "ok"
                        echo -e "${GREEN}Docker 升级完成，所有配置均已保留！${RESET}"
                    else
                        echo -e "${RED}Docker 升级后重启失败，请运行 journalctl -u docker 排查！${RESET}"
                    fi
                else
                    echo -e "${RED}未检测到 Docker，请先执行选项 1 安装。${RESET}"
                fi
                pause_return ;;
            3)
                confirm_danger "高危操作：将卸载 Docker 并永久销毁 /var/lib/docker 下所有容器、镜像和数据卷！" || continue
                systemctl stop docker >/dev/null 2>&1 || true
                systemctl stop docker.socket >/dev/null 2>&1 || true
                apt-get purge -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin docker-ce-rootless-extras || true
                rm -rf /var/lib/docker /var/lib/containerd /etc/docker /etc/systemd/system/docker.service.d
                audit_log "DOCKER_UNINSTALL" "purged_all"
                echo -e "${GREEN}Docker 已彻底卸载。${RESET}"
                pause_return ;;
            0) return ;;
        esac
    done
}

menu_docker_containers() {
    while true; do
        if ! command -v docker >/dev/null 2>&1; then
            ui_clear
            echo -e "${RED}未检测到 Docker！${RESET}"
            sleep 2
            return
        fi
        local ps_out=""
        ps_out=$(docker ps --format "table {{.ID}}\t{{.Names}}\t{{.Status}}" 2>/dev/null || true)

        ui_frame_begin
        ui_frame_header "容器操作管理"
        ui_frame_add "  ${YELLOW}--> 当前运行的容器列表：${RESET}"
        [[ -n "$ps_out" ]] && ui_frame_add "$ps_out"
        ui_frame_line "-"
        ui_frame_add "  1. 启动指定容器"
        ui_frame_add "  2. 停止指定容器"
        ui_frame_add "  3. 重启指定容器"
        ui_frame_add "  4. 删除容器 (需二次确认)"
        ui_frame_add "  5. 进入容器 (exec bash/sh)"
        ui_frame_add "  6. 查看容器日志 (logs)"
        ui_frame_add "  7. 安全更新容器 (Compose 滚动 / Digest 检查)"
        ui_frame_add "  0. 返回上一级"
        ui_frame_line "="
        ui_frame_flush
        local c_choice="" cids=""
        local -a cid_arr=()
        read -r -p "请选择操作 [0-7]: " c_choice

        case "$c_choice" in
            1)
                docker ps -a --format "table {{.ID}}\t{{.Names}}\t{{.Status}}"
                read -r -p "输入要启动的容器 ID/名称 (空格分隔): " cids
                read -r -a cid_arr <<< "$cids"
                if [[ ${#cid_arr[@]} -gt 0 ]]; then
                    docker start "${cid_arr[@]}" && audit_log "DOCKER_START" "targets=${cids}" && echo -e "${GREEN}启动成功！${RESET}"
                fi
                pause_return ;;
            2)
                read -r -p "输入要停止的容器 ID/名称 (空格分隔): " cids
                read -r -a cid_arr <<< "$cids"
                if [[ ${#cid_arr[@]} -gt 0 ]]; then
                    confirm_action "确认停止容器: ${cids}？" || continue
                    docker stop "${cid_arr[@]}" && audit_log "DOCKER_STOP" "targets=${cids}" && echo -e "${GREEN}已停止！${RESET}"
                    pause_return
                fi ;;
            3)
                read -r -p "输入要重启的容器 ID/名称 (空格分隔): " cids
                read -r -a cid_arr <<< "$cids"
                if [[ ${#cid_arr[@]} -gt 0 ]]; then
                    docker restart "${cid_arr[@]}" && audit_log "DOCKER_RESTART" "targets=${cids}" && echo -e "${GREEN}已重启！${RESET}"
                    pause_return
                fi ;;
            4)
                docker ps -a --format "table {{.ID}}\t{{.Names}}\t{{.Image}}\t{{.Status}}"
                read -r -p "输入要强制删除的容器 ID/名称 (空格分隔): " cids
                read -r -a cid_arr <<< "$cids"
                if [[ ${#cid_arr[@]} -gt 0 ]]; then
                    confirm_danger "即将强制销毁容器 [${cids}]！" || continue
                    docker rm -f "${cid_arr[@]}" && audit_log "DOCKER_RM" "targets=${cids}" && echo -e "${GREEN}已删除！${RESET}"
                    pause_return
                fi ;;
            5)
                local cname=""
                read -r -p "输入容器名称或 ID: " cname
                [[ -n "$cname" ]] && { docker exec -it "$cname" /bin/bash || docker exec -it "$cname" /bin/sh; } ;;
            6)
                docker ps -a --format "table {{.ID}}\t{{.Names}}\t{{.Status}}"
                local cname=""
                read -r -p "输入容器名称或 ID: " cname
                [[ -n "$cname" ]] && docker logs --tail 200 "$cname"
                pause_return ;;
            7)
                docker ps -a --format "table {{.ID}}\t{{.Names}}\t{{.Image}}\t{{.Status}}"
                local CONTAINER_ID="" CID=""
                read -r -p "请输入要检查更新的容器 ID 或名称: " CONTAINER_ID
                CID=$(docker ps -aq --filter "id=$CONTAINER_ID" | head -n 1 || true)
                [[ -z "$CID" ]] && CID=$(docker ps -aq --filter "name=^/${CONTAINER_ID}$" | head -n 1 || true)
                if [[ -n "$CID" ]]; then
                    local CNAME IMAGE OLD_IMAGE_ID IMAGE_TO_PULL NEW_IMAGE_ID COMPOSE_DIR COMPOSE_SVC
                    CNAME=$(docker inspect --format='{{.Name}}' "$CID" | sed 's#^/##')
                    IMAGE=$(docker inspect --format='{{.Config.Image}}' "$CID")
                    OLD_IMAGE_ID=$(docker inspect --format='{{.Image}}' "$CID")
                    COMPOSE_DIR=$(docker inspect --format='{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$CID" 2>/dev/null || true)
                    COMPOSE_SVC=$(docker inspect --format='{{index .Config.Labels "com.docker.compose.service"}}' "$CID" 2>/dev/null || true)

                    if [[ -n "$COMPOSE_DIR" && -d "$COMPOSE_DIR" ]]; then
                        echo -e "${CYAN}检测到 Compose 托管容器: dir=${COMPOSE_DIR}, service=${COMPOSE_SVC}${RESET}"
                        confirm_action "确认在该 Compose 目录安全执行 pull + up -d 滚动更新吗？" || continue
                        if docker compose version >/dev/null 2>&1; then
                            (cd "$COMPOSE_DIR" && docker compose pull "$COMPOSE_SVC" && docker compose up -d "$COMPOSE_SVC")
                            audit_log "DOCKER_COMPOSE_UPDATE" "dir=${COMPOSE_DIR} svc=${COMPOSE_SVC}"
                        elif command -v docker-compose >/dev/null 2>&1; then
                            (cd "$COMPOSE_DIR" && docker-compose pull "$COMPOSE_SVC" && docker-compose up -d "$COMPOSE_SVC")
                            audit_log "DOCKER_COMPOSE_UPDATE" "dir=${COMPOSE_DIR} svc=${COMPOSE_SVC}"
                        else
                            echo -e "${RED}未检测到 docker compose 或 docker-compose 命令！${RESET}"
                        fi
                    else
                        IMAGE_TO_PULL="${IMAGE}"
                        [[ "$IMAGE" != *:* && "$IMAGE" != *@* ]] && IMAGE_TO_PULL="${IMAGE}:latest"
                        echo -e "${YELLOW}--> 正在拉取镜像 ${IMAGE_TO_PULL} 进行对比...${RESET}"
                        if docker pull "$IMAGE_TO_PULL"; then
                            NEW_IMAGE_ID=$(docker image inspect --format='{{.Id}}' "$IMAGE_TO_PULL" 2>/dev/null || true)
                            if [[ -n "$NEW_IMAGE_ID" && "$NEW_IMAGE_ID" == "$OLD_IMAGE_ID" ]]; then
                                echo -e "${GREEN}镜像已是最新，无需重建！${RESET}"
                            else
                                echo -e "${YELLOW}检测到新镜像已拉取 (${NEW_IMAGE_ID:0:19})！${RESET}"
                                echo -e "${CYAN}为保证生产安全，本工具不使用第三方动态 eval 重建容器。${RESET}"
                                echo -e "${CYAN}请使用您维护的 docker compose 或原部署脚本执行重建，以下为该容器当前关键参数参考：${RESET}"
                                docker inspect --format='Image: {{.Config.Image}} | RestartPolicy: {{.HostConfig.RestartPolicy.Name}} | Binds: {{.HostConfig.Binds}} | Ports: {{.HostConfig.PortBindings}}' "$CID"
                            fi
                        else
                            echo -e "${RED}镜像拉取失败，原容器未受任何影响。${RESET}"
                        fi
                    fi
                else
                    echo -e "${RED}未找到对应的容器！${RESET}"
                fi
                pause_return ;;
            0) return ;;
        esac
    done
}

menu_docker_images() {
    while true; do
        if ! command -v docker >/dev/null 2>&1; then
            ui_clear
            echo -e "${RED}未检测到 Docker！${RESET}"
            sleep 2
            return
        fi
        local img_out=""
        img_out=$(docker images --format "table {{.ID}}\t{{.Repository}}\t{{.Tag}}\t{{.Size}}" 2>/dev/null || true)

        ui_frame_begin
        ui_frame_header "镜像与安全清理管理"
        ui_frame_add "  ${YELLOW}--> 本地镜像列表：${RESET}"
        [[ -n "$img_out" ]] && ui_frame_add "$img_out"
        ui_frame_line "-"
        ui_frame_add "  1. 删除指定镜像"
        ui_frame_add "  2. 清理无用镜像/容器/缓存 (保留全部 Volume 卷)"
        ui_frame_add "  3. 清理孤立数据卷 (高危：先列清单 + 独立二次确认)"
        ui_frame_add "  0. 返回上一级"
        ui_frame_line "="
        ui_frame_flush
        local i_choice=""
        read -r -p "请选择操作 [0-3]: " i_choice

        case "$i_choice" in
            1)
                local iids=""
                local -a iid_arr=()
                read -r -p "请输入要删除的镜像 ID (空格分隔): " iids
                read -r -a iid_arr <<< "$iids"
                if [[ ${#iid_arr[@]} -gt 0 ]]; then
                    confirm_action "确认删除镜像: ${iids}？" || continue
                    docker rmi "${iid_arr[@]}" && audit_log "DOCKER_RMI" "targets=${iids}" && echo -e "${GREEN}已删除！${RESET}"
                    pause_return
                fi ;;
            2)
                confirm_action "确认清理所有已停止容器、未使用的镜像及缓存 (不触碰数据卷)？" || continue
                docker system prune -a -f
                audit_log "DOCKER_PRUNE_SAFE" "ok"
                echo -e "${GREEN}安全清理完成！${RESET}"
                pause_return ;;
            3)
                echo -e "${YELLOW}--> 当前孤立 (dangling) 数据卷列表：${RESET}"
                docker volume ls -f dangling=true
                echo ""
                confirm_danger "高危操作：即将永久删除以上所有未挂载的孤立数据卷！" || continue
                docker volume prune -f
                audit_log "DOCKER_VOLUME_PRUNE" "ok"
                echo -e "${GREEN}孤立数据卷已清理。${RESET}"
                pause_return ;;
            0) return ;;
        esac
    done
}

menu_docker_config() {
    local daemon_file="/etc/docker/daemon.json"
    apply_daemon_json_safely() {
        local candidate_json="$1"
        local bak_json=""
        mkdir -p /etc/docker
        if [[ -f "$daemon_file" ]]; then
            bak_json=$(mktemp)
            cp -a "$daemon_file" "$bak_json"
        fi
        atomic_replace_file "$candidate_json" "$daemon_file" 644
        if systemctl restart docker >/dev/null 2>&1; then
            [[ -n "$bak_json" ]] && rm -f "$bak_json"
            return 0
        fi
        echo -e "${RED}Docker 重启失败！正在自动回滚原 daemon.json ...${RESET}"
        if [[ -n "$bak_json" && -f "$bak_json" ]]; then
            mv -f "$bak_json" "$daemon_file"
        else
            rm -f "$daemon_file"
        fi
        systemctl restart docker >/dev/null 2>&1 || true
        return 1
    }

    while true; do
        if ! command -v docker >/dev/null 2>&1; then
            ui_clear
            echo -e "${RED}未检测到 Docker！${RESET}"
            sleep 2
            return
        fi
        if ! command -v jq >/dev/null 2>&1; then
            ui_clear
            echo -e "${RED}需先安装 jq 工具 (菜单 1->4)！${RESET}"
            pause_return
            return
        fi

        local current_mirrors="" ipv6_status="false" log_driver="default"
        if [[ -f "$daemon_file" ]]; then
            local jq_out=""
            jq_out=$(jq -r '[
                ((.["registry-mirrors"] // []) | join(" | ")),
                ((.ipv6 // false) | tostring),
                (.["log-driver"] // "default")
            ] | @tsv' "$daemon_file" 2>/dev/null || true)
            if [[ -n "$jq_out" ]]; then
                IFS=$'\t' read -r current_mirrors ipv6_status log_driver <<< "$jq_out"
                current_mirrors="${current_mirrors// | /$'\n    '}"
            fi
        fi

        ui_frame_begin
        ui_frame_header "Docker 守护进程安全配置"
        ui_frame_add " ${BLUE}当前加速器:${RESET}"
        if [[ -n "$current_mirrors" ]]; then
            ui_frame_add "${GREEN}    $current_mirrors${RESET}"
        else
            ui_frame_add "${WHITE}    未配置${RESET}"
        fi
        if [[ "$ipv6_status" == "true" ]]; then
            ui_frame_add " ${BLUE}IPv6 状态 :${RESET} ${GREEN}已启用${RESET}"
        else
            ui_frame_add " ${BLUE}IPv6 状态 :${RESET} ${YELLOW}未启用${RESET}"
        fi
        ui_frame_add " ${BLUE}日志驱动  :${RESET} ${WHITE}${log_driver}${RESET}"
        ui_frame_line "-"
        ui_frame_add "  1. 添加全局镜像加速器 (立即验证重启)"
        ui_frame_add "  2. 清空所有镜像加速器"
        ui_frame_add "  3. 启用 Docker 内部 IPv6 支持 (严格 CIDR 校验)"
        ui_frame_add "  4. 禁用 Docker 内部 IPv6 支持"
        ui_frame_add "  5. 开启容器日志轮转 (json-file 50m x 3)"
        ui_frame_add "  0. 返回上一级"
        ui_frame_line "="
        ui_frame_flush
        local conf_choice=""
        read -r -p "请选择操作 [0-5]: " conf_choice

        case "$conf_choice" in
            1)
                echo "  1. [中国大陆] 腾讯云内网源 (ccs.tencentyun.com)"
                echo "  2. [中国大陆] 道客云源 (https://docker.m.daocloud.io)"
                echo "  3. [美欧亚太] Google GCR 源 (https://mirror.gcr.io)"
                echo "  4. [自 定 义] 手动输入加速源 URL"
                local mirror_sel="" mirror_url=""
                read -r -p "请选择 [1-4]: " mirror_sel
                case "$mirror_sel" in
                    1) mirror_url="https://mirror.ccs.tencentyun.com" ;;
                    2) mirror_url="https://docker.m.daocloud.io" ;;
                    3) mirror_url="https://mirror.gcr.io" ;;
                    4) read -r -p "请输入 URL (https://...): " mirror_url; mirror_url=$(echo "$mirror_url" | tr -d '[:space:]') ;;
                    *) continue ;;
                esac
                if [[ "$mirror_url" =~ ^https?://[^[:space:]]+ ]]; then
                    local temp_file
                    temp_file=$(mktemp)
                    if [[ -s "$daemon_file" ]]; then
                        if jq empty "$daemon_file" >/dev/null 2>&1; then
                            jq --arg url "$mirror_url" '.["registry-mirrors"] = ((.["registry-mirrors"] // []) + [$url] | unique)' "$daemon_file" > "$temp_file"
                        else
                            cp -a "$daemon_file" "${daemon_file}.broken_$(date +%s)"
                            echo -e "${YELLOW}检测到原 daemon.json 语法损坏，已自动备份并重建。${RESET}"
                            jq -n --arg url "$mirror_url" '{"registry-mirrors": [$url]}' > "$temp_file"
                        fi
                    else
                        jq -n --arg url "$mirror_url" '{"registry-mirrors": [$url]}' > "$temp_file"
                    fi
                    if apply_daemon_json_safely "$temp_file"; then
                        audit_log "DOCKER_MIRROR_ADD" "url=${mirror_url}"
                        echo -e "${GREEN}加速源已生效！${RESET}"
                    fi
                else
                    echo -e "${RED}无效的 URL！${RESET}"
                fi
                pause_return ;;
            2)
                if [[ -f "$daemon_file" ]] && jq empty "$daemon_file" >/dev/null 2>&1; then
                    local temp_file
                    temp_file=$(mktemp)
                    jq 'del(.["registry-mirrors"])' "$daemon_file" > "$temp_file"
                    apply_daemon_json_safely "$temp_file" && echo -e "${GREEN}加速器已清空并生效！${RESET}"
                fi
                pause_return ;;
            3)
                if [[ ! -d /proc/sys/net/ipv6 ]] || [[ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 1)" == "1" ]]; then
                    echo -e "${RED}拦截：宿主机已禁用 IPv6！请先在 [1->3] 恢复宿主机 IPv6。${RESET}"
                    pause_return
                    continue
                fi
                local ipv6_subnet=""
                read -r -p "请输入 IPv6 CIDR 子网 (默认 fd00:dead:beef::/48): " ipv6_subnet
                [[ -z "$ipv6_subnet" ]] && ipv6_subnet="fd00:dead:beef::/48"
                if ! is_valid_ipv6_cidr "$ipv6_subnet"; then
                    echo -e "${RED}IPv6 CIDR 格式无效！${RESET}"
                    pause_return
                    continue
                fi
                local temp_file
                temp_file=$(mktemp)
                if [[ -s "$daemon_file" ]]; then
                    if jq empty "$daemon_file" >/dev/null 2>&1; then
                        jq --arg subnet "$ipv6_subnet" '. + {"ipv6": true, "fixed-cidr-v6": $subnet, "ip6tables": true}' "$daemon_file" > "$temp_file"
                    else
                        cp -a "$daemon_file" "${daemon_file}.broken_$(date +%s)"
                        echo -e "${YELLOW}检测到原 daemon.json 语法损坏，已自动备份并重建。${RESET}"
                        jq -n --arg subnet "$ipv6_subnet" '{"ipv6": true, "fixed-cidr-v6": $subnet, "ip6tables": true}' > "$temp_file"
                    fi
                else
                    jq -n --arg subnet "$ipv6_subnet" '{"ipv6": true, "fixed-cidr-v6": $subnet, "ip6tables": true}' > "$temp_file"
                fi
                if apply_daemon_json_safely "$temp_file"; then
                    audit_log "DOCKER_IPV6_ENABLE" "subnet=${ipv6_subnet}"
                    echo -e "${GREEN}Docker IPv6 已配置并生效！${RESET}"
                fi
                pause_return ;;
            4)
                if [[ -f "$daemon_file" ]] && jq empty "$daemon_file" >/dev/null 2>&1; then
                    local temp_file
                    temp_file=$(mktemp)
                    jq 'del(.ipv6) | del(.["fixed-cidr-v6"]) | del(.ip6tables)' "$daemon_file" > "$temp_file"
                    apply_daemon_json_safely "$temp_file" && echo -e "${GREEN}Docker IPv6 支持已移除并生效！${RESET}"
                fi
                pause_return ;;
            5)
                local temp_file
                temp_file=$(mktemp)
                if [[ -s "$daemon_file" ]]; then
                    if jq empty "$daemon_file" >/dev/null 2>&1; then
                        jq '. + {"log-driver": "json-file", "log-opts": {"max-size": "50m", "max-file": "3"}}' "$daemon_file" > "$temp_file"
                    else
                        cp -a "$daemon_file" "${daemon_file}.broken_$(date +%s)"
                        echo -e "${YELLOW}检测到原 daemon.json 语法损坏，已自动备份并重建。${RESET}"
                        jq -n '{"log-driver": "json-file", "log-opts": {"max-size": "50m", "max-file": "3"}}' > "$temp_file"
                    fi
                else
                    jq -n '{"log-driver": "json-file", "log-opts": {"max-size": "50m", "max-file": "3"}}' > "$temp_file"
                fi
                if apply_daemon_json_safely "$temp_file"; then
                    audit_log "DOCKER_LOG_ROTATE" "50mx3"
                    echo -e "${GREEN}日志轮转已启用 (对新创建容器生效)！${RESET}"
                fi
                pause_return ;;
            0) return ;;
        esac
    done
}

menu_docker_watchtower() {
    while true; do
        if ! command -v docker >/dev/null 2>&1; then
            ui_clear
            echo -e "${RED}未检测到 Docker！${RESET}"
            sleep 2
            return
        fi

        local watchtower_id="" wt_status="" wt_line=""
        wt_line=$(docker ps -a --filter "name=^/watchtower$" --format "{{.ID}}\t{{.Status}}" 2>/dev/null | head -n 1 || true)
        if [[ -n "$wt_line" ]]; then
            watchtower_id="${wt_line%%$'\t'*}"
            wt_status="${wt_line#*$'\t'}"
        fi

        ui_frame_begin
        ui_frame_header "Watchtower 自动更新管理"
        if [[ -n "$watchtower_id" ]]; then
            ui_frame_add " ${BLUE}运行状态:${RESET} ${GREEN}已部署 (${wt_status})${RESET}"
        else
            ui_frame_add " ${BLUE}运行状态:${RESET} ${YELLOW}未部署${RESET}"
        fi

        ui_frame_line "-"
        ui_frame_add "  1. 部署安全自动更新 (强制 --label-enable 模式)"
        ui_frame_add "  2. 删除 Watchtower"
        ui_frame_add "  3. 查看 Watchtower 日志"
        ui_frame_add "  0. 返回上一级"
        ui_frame_line "="
        ui_frame_flush
        local wt_choice=""
        read -r -p "请选择操作 [0-3]: " wt_choice

        case "$wt_choice" in
            1)
                echo -e "${YELLOW}安全说明：为避免凌晨误升级数据库等有状态服务，本工具强制启用 --label-enable。${RESET}"
                echo -e "${YELLOW}只有显式添加了 label com.centurylinklabs.watchtower.enable=true 的容器才会被更新。${RESET}"
                confirm_action "确认部署 Watchtower 吗？" || continue
                [[ -n "$watchtower_id" ]] && docker rm -f "$watchtower_id" >/dev/null
                local wt_img="nickfedor/watchtower:latest" pull_ok=0
                docker pull "$wt_img" >/dev/null 2>&1 && pull_ok=1
                if [[ "$pull_ok" -ne 1 ]]; then
                    wt_img="containrrr/watchtower:latest"
                    docker pull "$wt_img" >/dev/null 2>&1 && pull_ok=1
                fi
                if [[ "$pull_ok" -ne 1 ]]; then
                    echo -e "${RED}拉取 Watchtower 镜像失败！${RESET}"
                    pause_return
                    continue
                fi
                local host_tz="UTC"
                [[ -f /etc/timezone ]] && host_tz=$(tr -d '[:space:]' < /etc/timezone)
                if docker run -d --name watchtower --restart unless-stopped \
                    -e TZ="${host_tz}" \
                    -v /var/run/docker.sock:/var/run/docker.sock \
                    "$wt_img" --label-enable --schedule "0 0 2 * * *" --cleanup; then
                    audit_log "WATCHTOWER_DEPLOY" "label_enable=true tz=${host_tz}"
                    echo -e "${GREEN}Watchtower (--label-enable) 部署成功！${RESET}"
                else
                    echo -e "${RED}部署失败！${RESET}"
                fi
                pause_return ;;
            2)
                [[ -n "$watchtower_id" ]] && docker rm -f "$watchtower_id" >/dev/null
                audit_log "WATCHTOWER_REMOVE" "ok"
                echo -e "${GREEN}Watchtower 已移除。${RESET}"
                pause_return ;;
            3)
                [[ -n "$watchtower_id" ]] && docker logs --tail 100 watchtower || echo -e "${RED}Watchtower 未部署。${RESET}"
                pause_return ;;
            0) return ;;
        esac
    done
}

menu_docker_main() {
    local dk_ver=""
    if command -v docker >/dev/null 2>&1; then
        dk_ver=$(docker -v 2>/dev/null | awk '{print $3}' | tr -d ',' || true)
    fi

    while true; do
        ui_frame_begin
        ui_frame_header "[7] Docker 综合管理"
        if [[ -n "$dk_ver" ]]; then
            ui_frame_add " ${BLUE}Docker 状态:${RESET} ${GREEN}正常运行 (v${dk_ver})${RESET}"
        else
            ui_frame_add " ${BLUE}Docker 状态:${RESET} ${RED}未安装${RESET}"
        fi
        ui_frame_line "-"
        ui_frame_add "  1. 引擎管理: Docker 官方 APT 部署 / 安全升级 / 卸载"
        ui_frame_add "  2. 容器管家: 启停 / 日志 / Compose 安全更新"
        ui_frame_add "  3. 镜像清理: 删镜像 / 安全清理 / 孤立卷清理"
        ui_frame_add "  4. 守护配置: 加速器 / IPv6 (CIDR 校验) / 日志轮转"
        ui_frame_add "  5. 自动维护: Watchtower (--label-enable 安全模式)"
        ui_frame_add "  0. 返回主菜单"
        ui_frame_line "="
        ui_frame_flush
        local d_main_choice=""
        read -r -p "请选择操作 [0-5]: " d_main_choice

        case "$d_main_choice" in
            1)
                install_docker
                if command -v docker >/dev/null 2>&1; then
                    dk_ver=$(docker -v 2>/dev/null | awk '{print $3}' | tr -d ',' || true)
                else
                    dk_ver=""
                fi ;;
            2) menu_docker_containers ;;
            3) menu_docker_images ;;
            4) menu_docker_config ;;
            5) menu_docker_watchtower ;;
            0) return ;;
            *) echo -e "${RED}无效选择${RESET}" && sleep 1 ;;
        esac
    done
}

# ==========================================
# 主菜单 (看板与受控交互)
# ==========================================
main_menu() {
    while true; do
        RAM_INFO=$(awk '
            /^MemTotal:/     { mt = $2 }
            /^MemAvailable:/ { ma = $2 }
            /^SwapTotal:/    { st = $2 }
            END {
                mu = (mt > ma ? mt - ma : 0)
                printf "%.1f GB / %.1f GB (Swap: %.1f GB)", mu / 1048576, mt / 1048576, st / 1048576
            }
        ' /proc/meminfo 2>/dev/null || echo "unknown")
        DISK_INFO=$(df -Ph / | awk 'NR==2 {printf "%s / %s (%s)", $3, $2, $5}')

        local main_w="$UI_TERM_W" opt6_label="综合测试脚本合集 (NQ / 回程 / 解锁 / TCP)"
        if (( main_w >= 68 )); then
            opt6_label="综合测试脚本合集 (NQ / NetQuality / 回程 / 解锁 / TcpQuality)"
        fi

        ui_frame_begin
        ui_frame_banner "$SCRIPT_TITLE" "$main_w"
        ui_frame_add " ${BLUE}系统环境 :${RESET} ${WHITE}${SYS_PRETTY_NAME} (${VIRT_TYPE})${RESET}"
        ui_frame_add " ${BLUE}当前内核 :${RESET} ${WHITE}${KERNEL_DISPLAY}${RESET}"
        ui_frame_add " ${BLUE}CPU 信息 :${RESET} ${WHITE}${CPU_INFO}${RESET}"
        ui_frame_add " ${BLUE}内存状态 :${RESET} ${WHITE}${RAM_INFO}${RESET}"
        ui_frame_add " ${BLUE}硬盘占用 :${RESET} ${WHITE}${DISK_INFO}${RESET}"
        ui_frame_line "-" "$main_w"
        ui_frame_add " ${BLUE}内网 IPv4:${RESET} ${WHITE}${LOCAL_IP_STR}${RESET}"
        ui_frame_add " ${BLUE}公网 IPv4:${RESET} ${GREEN}${PUBLIC_IPV4}${RESET}"
        ui_frame_add " ${BLUE}公网 IPv6:${RESET} ${GREEN}${PUBLIC_IPV6}${RESET}"
        ui_frame_add " ${BLUE}网络 ASN :${RESET} ${WHITE}${IP_ASN}${RESET}"
        ui_frame_add " ${BLUE}地理位置 :${RESET} ${WHITE}${IP_LOC}${RESET}"
        ui_frame_line "-" "$main_w"
        ui_frame_add "  ${YELLOW}1.${RESET} 系统基础与基线设置 (主机名 / Swap / IPv6 / 基线)"
        ui_frame_add "  ${YELLOW}2.${RESET} 节点创建与反代 (E-Shoes / EasyCaddy)"
        ui_frame_add "  ${YELLOW}3.${RESET} 实用工具箱 (测速 / DDNS / DNS / 网络探针)"
        ui_frame_add "  ${YELLOW}4.${RESET} 综合安全防御配置 (UFW / Fail2Ban / SSH)"
        ui_frame_add "  ${YELLOW}5.${RESET} 内核管理与安全清理 (保留回滚内核)"
        ui_frame_add "  ${YELLOW}6.${RESET} ${opt6_label}"
        ui_frame_add "  ${YELLOW}7.${RESET} Docker 综合管理"
        ui_frame_add "  ${CYAN}r.${RESET} 刷新公网 IP 与系统状态缓存"
        ui_frame_add "  ${RED}9.${RESET} 重启服务器 (Reboot，按 Y 确认)"
        ui_frame_add "  ${WHITE}0.${RESET} 退出脚本"
        ui_frame_line "=" "$main_w"
        ui_frame_flush

        local choice=""
        read -r -p "  请输入选项: " choice
        case "$choice" in
            1) menu_system_base ;;
            2) menu_services ;;
            3) manage_tools ;;
            4) menu_security ;;
            5) manage_kernel ;;
            6) run_network_tests ;;
            7) menu_docker_main ;;
            r|R) load_system_info force ;;
            9)
                if confirm_danger "警告：即将重启整台生产服务器，所有在线服务和 SSH 会话将中断！"; then
                    audit_log "SYSTEM_REBOOT" "manual_menu"
                    reboot
                fi ;;
            0) exit 0 ;;
            *) sleep 1 ;;
        esac
    done
}

# ==========================================
# 启动流程 (绝不静默升级或删内核)
# ==========================================
acquire_lock
VIRT_TYPE=$(detect_virt_type)
SYS_ARCH=$(dpkg --print-architecture 2>/dev/null || uname -m)
ui_refresh_term_width
trap 'ui_refresh_term_width' WINCH
check_kernel_notice
load_system_info
main_menu
