#!/bin/bash
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"

# ======================================================================
# VPS 综合初始化与管理工具 (6.2 终极复核稳定版)
# 包含 BBR 状态实时探测、极致排版与 Docker 引擎全栈管理
# 联动修复：UFW 启用时自动识别并放行已安装的 E-Shoes 节点端口 (TCP/UDP)
# 联动修复：系统禁用/恢复 IPv6 时自动同步切换 E-Shoes 监听栈 ([::] <-> 0.0.0.0) 防 Panic
# 联动修复：精准替换 E-Shoes 默认加密常量，兼容双栈拉取与脚本完整性校验
# 系统修复：修复 Debian 12/13 无 auth.log 导致 Fail2Ban 启动崩溃 (启用 systemd 后端)
# 系统修复：SSH 改端口深度兼容 Ubuntu 22.10/24.04 ssh.socket + 双端口护盾 + 实测监听防锁死
# 系统修复：内核锁定基于包依赖精准识别 + GRUB 层级解析 + 重启核验后再清理旧内核
# 系统增强：全局注入 APT/DPkg 120s 锁等待与无交互配置保留，全命令兼容中文/英文 Locale
# 系统增强：独立 Swap 综合管理面板，支持 UUID/PARTUUID 彻底清理、Btrfs 兼容与防叠加重建
# 工具强化：Caddy(.tar.gz)/TCPing(-static)/LibreSpeed(-4/-6)/DDNS 全链路容灾与信号保护
# ======================================================================

export DEBIAN_FRONTEND=noninteractive
APT_OPTS=(-o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold")

# ================== 颜色代码与风格统一 ==================
RED='\033[1;31m'
GREEN='\033[1;32m'
YELLOW='\033[1;33m'
BLUE='\033[1;34m'
MAGENTA='\033[1;35m'
CYAN='\033[1;36m'
WHITE='\033[1;37m'
RESET='\033[0m'

# ==========================================
# 全局路径与联动配置
# ==========================================
CADDYFILE="/etc/caddy/Caddyfile"
BACKUP_CADDYFILE="${CADDYFILE}.bak"
PROXY_CONFIG_FILE="/root/caddy_reverse_proxies.txt"
SHOES_CONF_FILE="/etc/shoes/config.yaml"
SHOES_ENV_FILE="/etc/shoes/.env"

# 确保使用 root 权限运行
if [[ $EUID -ne 0 ]]; then
   echo -e "${RED}错误：请使用 root 用户运行此脚本${RESET}"
   exit 1
fi

# 自动等待后台 apt/dpkg 锁释放（最长等待 120 秒），避免刚开机的 VPS 初始化占锁报错中断
if [ -d /etc/apt/apt.conf.d ]; then
    echo 'DPkg::Lock::Timeout "120";' > /etc/apt/apt.conf.d/99-lock-timeout 2>/dev/null || true
fi

# 系统版本预检
if [ -f /etc/os-release ]; then
    . /etc/os-release
    OS_ID=${ID}
    OS_CODENAME=${VERSION_CODENAME}
    OS_VER=${VERSION_ID}
    SYS_PRETTY_NAME=${PRETTY_NAME}
else
    echo -e "${RED}错误：无法识别的操作系统，此脚本仅支持 Debian / Ubuntu。${RESET}"
    exit 1
fi

# ==========================================
# 通用辅助函数
# ==========================================
is_valid_port() {
    local p="$1"
    [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 ))
}

is_valid_ipv4() {
    local ip="$1"
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local IFS='.'
    local -a octets=($ip)
    local o
    for o in "${octets[@]}"; do
        (( 10#$o >= 0 && 10#$o <= 255 )) || return 1
    done
    return 0
}

is_valid_ip() {
    local ip="$1"
    is_valid_ipv4 "$ip" && return 0
    [[ "$ip" == *:* && "$ip" =~ ^[0-9a-fA-F:]+$ ]] && return 0
    return 1
}

# 安全追加公钥到 authorized_keys (自动补齐缺失的末尾换行符防公钥粘连失效)
append_authorized_key() {
    local auth_file="$1"
    local pubkey="$2"
    mkdir -p "$(dirname "$auth_file")" && chmod 700 "$(dirname "$auth_file")"
    touch "$auth_file" && chmod 600 "$auth_file"
    if [[ -s "$auth_file" ]] && [[ "$(tail -c 1 "$auth_file" | wc -l)" -eq 0 ]]; then
        echo "" >> "$auth_file"
    fi
    printf '%s\n' "$pubkey" >> "$auth_file"
}

# GitHub 最新版本号免 API 限流兜底获取
get_github_latest_tag() {
    local repo="$1"
    local tag=""
    tag=$(curl -sL -A "Mozilla/5.0" --connect-timeout 6 --max-time 10 "https://api.github.com/repos/${repo}/releases/latest" \
        | grep '"tag_name":' | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/')
    if [[ -z "$tag" || "$tag" == "null" ]]; then
        tag=$(curl -sIL -A "Mozilla/5.0" --connect-timeout 6 --max-time 10 -o /dev/null -w '%{url_effective}' "https://github.com/${repo}/releases/latest" \
            | awk -F'/tag/' '{print $2}' | cut -d'?' -f1 | tr -d '\r\n[:space:]')
    fi
    echo "$tag"
}

# 检测系统是否启用了 Ubuntu 22.10+/24.04+ 的 ssh.socket 激活模式
is_ssh_socket_used() {
    systemctl is-enabled --quiet ssh.socket 2>/dev/null || systemctl is-active --quiet ssh.socket 2>/dev/null
}

# 为 ssh.socket 写入持久化端口覆盖配置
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

# 重启系统 SSH 守护进程 (含语法校验，完整兼容 sshd / ssh / Ubuntu 24.04 ssh.socket)
restart_ssh_service() {
    sshd -t >/dev/null 2>&1 || return 1
    if is_ssh_socket_used; then
        systemctl daemon-reload >/dev/null 2>&1
        # OpenSSH ssh.service 默认 KillMode=process，停止主守护进程不会断开现有 SSH 会话，但可彻底释放旧 socket fd
        systemctl stop ssh.service >/dev/null 2>&1 || true
        systemctl restart ssh.socket >/dev/null 2>&1 || return 1
        return 0
    fi
    systemctl restart sshd >/dev/null 2>&1 || systemctl restart ssh >/dev/null 2>&1
}

# ==========================================
# 通用网络探针与硬件状态提取函数 (加固版)
# ==========================================
fetch_v4() {
    local ip
    for url in "https://api-ipv4.ip.sb/ip" "http://ip.sb" "https://api.ipify.org" "https://ipv4.icanhazip.com" "http://ifconfig.me/ip"; do
        ip=$(curl -s4fL -A "Mozilla/5.0" --connect-timeout 3 --max-time 5 "$url" 2>/dev/null | tr -d '\r\n[:space:]')
        if is_valid_ipv4 "$ip"; then
            echo "$ip"
            return 0
        fi
    done
    echo "无法获取"
}

fetch_v6() {
    if [[ ! -d /proc/sys/net/ipv6 ]] || [[ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)" == "1" ]]; then
        echo "已禁用"
        return 0
    fi
    ip -6 addr show scope global 2>/dev/null | grep -q "inet6" || { echo "无 IPv6"; return 0; }
    local ip
    for url in "https://api-ipv6.ip.sb/ip" "https://v6.ident.me" "https://ipv6.icanhazip.com"; do
        ip=$(curl -s6fL -A "Mozilla/5.0" --connect-timeout 3 --max-time 4 "$url" 2>/dev/null | tr -d '\r\n[:space:]')
        if [[ "$ip" == *:* ]] && [[ "$ip" =~ ^[0-9a-fA-F:]+$ ]]; then
            echo "$ip"
            return 0
        fi
    done
    echo "无 IPv6"
}

load_system_info() {
    if ! command -v curl >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
        apt-get update -y >/dev/null 2>&1 && apt-get "${APT_OPTS[@]}" install -y curl jq ca-certificates >/dev/null 2>&1
    fi

    # 网络 IP 抓取 (优先通过路由表获取真实主网卡内网 IP，避开 docker0 等虚拟网桥)
    LOCAL_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | grep -oP 'src \K\S+' | head -n 1)
    [[ -z "$LOCAL_IP" ]] && LOCAL_IP=$(ip -4 addr show scope global 2>/dev/null | grep -oP '(?<=inet\s)\d+(\.\d+){3}' | head -n 1)
    [[ -z "$LOCAL_IP" ]] && LOCAL_IP="未分配"

    PUBLIC_IPV4=$(fetch_v4)
    PUBLIC_IPV6=$(fetch_v6)

    if [[ "$LOCAL_IP" == "$PUBLIC_IPV4" ]]; then
        LOCAL_IP_STR="同公网 IPv4 (网卡直通)"
    else
        LOCAL_IP_STR="$LOCAL_IP"
    fi

    # 内核与 BBR 状态实时抓取
    KERNEL_VER=$(uname -r)
    TCP_CONG=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
    TCP_QDISC=$(sysctl -n net.core.default_qdisc 2>/dev/null)
    if [[ "$TCP_CONG" == "bbr" && "$TCP_QDISC" == "fq" ]]; then
        KERNEL_EXTRA=" [BBR+FQ]"
    else
        KERNEL_EXTRA=""
    fi
    KERNEL_DISPLAY="${KERNEL_VER}${KERNEL_EXTRA}"

    # CPU 信息提取 (兼容 x86_64 与 ARM64 架构)
    CPU_CORES=$(nproc 2>/dev/null || echo "1")
    CPU_MODEL=$(awk -F: '/model name/ {name=$2} END {print name}' /proc/cpuinfo)
    if [[ -z "$CPU_MODEL" ]] && command -v lscpu >/dev/null 2>&1; then
        CPU_MODEL=$(LC_ALL=C lscpu 2>/dev/null | awk -F: '/Model name:/ {print $2; exit}')
    fi
    CPU_MODEL=$(echo "$CPU_MODEL" | sed 's/^[ \t]*//' | sed -e 's/(R)//g' -e 's/(TM)//g' -e 's/ CPU//g' -e 's/ Processor//g' -e 's/ \+/ /g')
    [[ -z "$CPU_MODEL" ]] && CPU_MODEL="$(uname -m)"

    if [ ${#CPU_MODEL} -gt 28 ]; then
        CPU_MODEL="${CPU_MODEL:0:25}..."
    fi
    CPU_INFO="${CPU_CORES} Core(s) | ${CPU_MODEL}"

    # ASN 与地理位置智能探针 (三级容灾，兼容纯 IPv6 与 jq 精准解析)
    IP_ASN=""
    IP_LOC=""
    local target_ip=""
    local curl_proto=()
    if is_valid_ipv4 "$PUBLIC_IPV4"; then
        target_ip="$PUBLIC_IPV4"
        curl_proto=(-4)
    fi

    # 节点 1: ip.sb GeoIP
    local geo_ipsb=""
    if [[ -n "$target_ip" ]]; then
        geo_ipsb=$(curl -sfL "${curl_proto[@]}" -A "Mozilla/5.0" -m 5 "https://api.ip.sb/geoip/${target_ip}" 2>/dev/null)
    else
        geo_ipsb=$(curl -sfL -A "Mozilla/5.0" -m 5 "https://api.ip.sb/geoip" 2>/dev/null)
    fi

    if [[ -n "$geo_ipsb" ]] && command -v jq >/dev/null 2>&1 && echo "$geo_ipsb" | jq -e '.asn' >/dev/null 2>&1; then
        local asn_num asn_org country city
        asn_num=$(echo "$geo_ipsb" | jq -r '.asn // empty')
        asn_org=$(echo "$geo_ipsb" | jq -r '.asn_organization // empty')
        country=$(echo "$geo_ipsb" | jq -r '.country // empty')
        city=$(echo "$geo_ipsb" | jq -r '.city // empty')
        [[ -n "$asn_num" ]] && IP_ASN="AS${asn_num}${asn_org:+ ${asn_org}}"
        [[ -n "$country" ]] && IP_LOC="${country}${city:+ / $city}"
    fi

    # 节点 2: ip-api.com 备用 (兼容双栈/纯 IPv6)
    if [[ -z "$IP_ASN" ]]; then
        local ip_api
        ip_api=$(curl -sfL "${curl_proto[@]}" -A "Mozilla/5.0" -m 5 "http://ip-api.com/line/${target_ip}?fields=status,country,city,as" 2>/dev/null)
        if [[ $(echo "$ip_api" | sed -n '1p') == "success" ]]; then
            local c_name c_city
            c_name=$(echo "$ip_api" | sed -n '2p')
            c_city=$(echo "$ip_api" | sed -n '3p')
            IP_LOC="${c_name}${c_city:+ / $c_city}"
            IP_ASN=$(echo "$ip_api" | sed -n '4p')
        fi
    fi

    # 节点 3: ipinfo.io 兜底
    if [[ -z "$IP_ASN" ]]; then
        local info_path="${target_ip:+${target_ip}/}"
        local ipinfo_json
        ipinfo_json=$(curl -sfL "${curl_proto[@]}" -A "Mozilla/5.0" -m 5 "https://ipinfo.io/${info_path}json" 2>/dev/null)
        if [[ -n "$ipinfo_json" ]] && command -v jq >/dev/null 2>&1 && echo "$ipinfo_json" | jq empty >/dev/null 2>&1; then
            IP_ASN=$(echo "$ipinfo_json" | jq -r '.org // empty')
            local c_code c_city
            c_code=$(echo "$ipinfo_json" | jq -r '.country // empty')
            c_city=$(echo "$ipinfo_json" | jq -r '.city // empty')
            [[ -n "$c_code" ]] && IP_LOC="${c_code}${c_city:+ / $c_city}"
        fi
    fi

    [[ -z "$IP_ASN" ]] && IP_ASN="Unknown ASN"
    [[ -z "$IP_LOC" || "$IP_LOC" == " / " ]] && IP_LOC="Unknown Location"

    if [ ${#IP_ASN} -gt 38 ]; then
        IP_ASN="${IP_ASN:0:35}..."
    fi
}

# ==========================================
# 初始化与环境配置
# ==========================================
auto_init() {
    if [ ! -f "/root/.vps_init_done" ]; then
        clear
        echo -e "${CYAN}[首次运行] 正在自动初始化 ${SYS_PRETTY_NAME} 基础环境...${RESET}"
        echo -e "${MAGENTA}-----------------------------------------------------------------------${RESET}"

        local init_ok=1
        echo -e "${YELLOW}--> 更新系统并安装基础依赖...${RESET}"
        if apt-get -y update && apt-get "${APT_OPTS[@]}" -y upgrade && \
           apt-get "${APT_OPTS[@]}" install -y curl wget socat cron sudo jq bc ca-certificates gnupg lsb-release; then
            systemctl enable --now cron >/dev/null 2>&1 || true
            update-grub 2>/dev/null || true
        else
            init_ok=0
            echo -e "${RED}警告：系统更新或基础依赖安装过程中出现错误，本次将不会标记初始化完成，下次运行会自动重试！${RESET}"
        fi

        echo -e "${YELLOW}--> 设置 IPv4 优先...${RESET}"
        if [ -f /etc/gai.conf ]; then
            sed -i 's/#precedence ::ffff:0:0\/96  100/precedence ::ffff:0:0\/96  100/' /etc/gai.conf
            grep -q "^precedence ::ffff:0:0/96  100" /etc/gai.conf || echo "precedence ::ffff:0:0/96  100" >> /etc/gai.conf
        else
            echo "precedence ::ffff:0:0/96  100" > /etc/gai.conf
        fi

        echo -e "${YELLOW}--> 安装 chrony 并配置时间自动同步...${RESET}"
        if apt-get "${APT_OPTS[@]}" install -y chrony; then
            systemctl enable --now chrony >/dev/null 2>&1 || systemctl enable --now chronyd >/dev/null 2>&1 || true
        fi

        echo -e "${YELLOW}--> 应用 BBR + FQ 强力持久化配置...${RESET}"
        [ -f /etc/sysctl.conf ] && sed -i '/net.core.default_qdisc/d; /net.ipv4.tcp_congestion_control/d' /etc/sysctl.conf
        mkdir -p /etc/sysctl.d
        cat > /etc/sysctl.d/99-bbr-optimization.conf <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
        sysctl --system >/dev/null 2>&1 || true

        if [[ "$OS_ID" == "debian" && -n "$OS_CODENAME" ]]; then
            echo -e "${YELLOW}--> 检测到 Debian 系统，正在探测并配置 ${OS_CODENAME}-backports 软件源...${RESET}"
            local REPO_COMPONENTS
            if [[ "$OS_VER" == "10" || "$OS_VER" == "11" ]]; then
                REPO_COMPONENTS="main contrib non-free"
            else
                REPO_COMPONENTS="main contrib non-free non-free-firmware"
            fi
            local BACKPORTS_FILE="/etc/apt/sources.list.d/${OS_CODENAME}-backports.list"
            echo "deb http://deb.debian.org/debian ${OS_CODENAME}-backports $REPO_COMPONENTS" > "$BACKPORTS_FILE"
            if ! apt-get -y update >/dev/null 2>&1; then
                echo -e "${YELLOW}提示：当前版本 (${OS_CODENAME}) 暂无官方 backports 仓库，已自动跳过以保持 apt 纯净。${RESET}"
                rm -f "$BACKPORTS_FILE"
                apt-get -y update >/dev/null 2>&1 || true
            fi
        fi

        if [[ "$init_ok" -eq 1 ]]; then
            touch "/root/.vps_init_done"
            echo -e "${GREEN}[初始化完成] 基础环境自动配置完毕！${RESET}\n"
        fi
        sleep 2
    fi
}

# ==========================================
# 模块 1：系统基础设置 (Hostname / Swap 全能管理 / IPv6 + Shoes 联动)
# ==========================================
setup_hostname() {
    clear
    local cur_hostname
    cur_hostname=$(hostname)
    echo -e "${CYAN}================ 系统主机名 (Hostname) 设置 ================${RESET}"
    echo -e " ${BLUE}当前主机名:${RESET} ${GREEN}${cur_hostname}${RESET}"
    echo -e "${MAGENTA}------------------------------------------------------------${RESET}"
    read -p "请输入新的主机名 (仅支持字母/数字/连字符/点，输入 0 或直接回车取消): " new_hostname
    new_hostname=$(echo "$new_hostname" | tr -d '[:space:]')

    if [[ -z "$new_hostname" || "$new_hostname" == "0" ]]; then
        return
    fi

    if [[ ! "$new_hostname" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*$ ]]; then
        echo -e "${RED}错误：主机名格式无效！仅允许字母、数字、连字符(-)及点(.)，且不能以连字符开头或结尾。${RESET}"
        echo "" && read -n 1 -s -r -p "按任意键返回..."
        return
    fi

    if ! hostnamectl set-hostname "$new_hostname" 2>/dev/null; then
        hostname "$new_hostname" 2>/dev/null || true
        echo "$new_hostname" > /etc/hostname
    fi

    if grep -q "^127\.0\.1\.1" /etc/hosts 2>/dev/null; then
        awk -v h="$new_hostname" '
            /^127\.0\.1\.1/ { print "127.0.1.1\t" h; next }
            { print }
        ' /etc/hosts > /etc/hosts.tmp && mv /etc/hosts.tmp /etc/hosts
    else
        echo -e "127.0.1.1\t$new_hostname" >> /etc/hosts
    fi
    echo -e "${GREEN}主机名已成功设置为: $new_hostname (已同步更新 /etc/hosts 防 sudo 卡顿)${RESET}"
    echo "" && read -n 1 -s -r -p "按任意键返回..."
}

# 辅助函数：安全卸载并彻底移除单个 Swap 项 (兼容任意路径 file 及 UUID/PARTUUID partition)
remove_single_swap_item() {
    local sw_path="$1"
    local sw_type="$2"
    # 安全清理内核标记的已删除后缀 \040(deleted)
    local clean_path
    clean_path=$(printf '%s' "$sw_path" | sed 's/\\040(deleted)$//')

    # 内存安全预检：确保可用物理内存足够容纳已用 Swap，避免触发 OOM
    local avail_mem_kb used_swap_kb
    avail_mem_kb=$(awk '/MemAvailable:/ {print $2; exit}' /proc/meminfo 2>/dev/null)
    avail_mem_kb=${avail_mem_kb:-9999999}
    used_swap_kb=$(awk -v p="$sw_path" '$1==p {print $4; exit}' /proc/swaps 2>/dev/null)
    used_swap_kb=${used_swap_kb:-0}

    if (( used_swap_kb > avail_mem_kb )); then
        echo -e "${RED}拦截：当前可用物理内存 ($((avail_mem_kb/1024)) MB) 小于该 Swap 已用数据 ($((used_swap_kb/1024)) MB)，强行关闭可能导致系统死机，请先释放内存或重启后再删！${RESET}"
        return 1
    fi

    # 预先采集块设备的 UUID / PARTUUID / 真实路径，用于精准清理 /etc/fstab 防重启复活
    local dev_real="" dev_uuid="" dev_partuuid=""
    dev_real=$(readlink -f "$clean_path" 2>/dev/null || echo "$clean_path")
    if [[ -b "$clean_path" ]] && command -v blkid >/dev/null 2>&1; then
        dev_uuid=$(blkid -s UUID -o value "$clean_path" 2>/dev/null || true)
        dev_partuuid=$(blkid -s PARTUUID -o value "$clean_path" 2>/dev/null || true)
    fi

    echo -e "${YELLOW}--> 正在卸载 Swap: ${clean_path} ...${RESET}"
    if awk 'NR>1 {print $1}' /proc/swaps 2>/dev/null | grep -qxF "$sw_path"; then
        if ! swapoff "$clean_path" 2>/dev/null && ! swapoff "$sw_path" 2>/dev/null; then
            echo -e "${RED}卸载 ${clean_path} 失败！${RESET}"
            return 1
        fi
    fi

    # 备份并清理 /etc/fstab 中的自动挂载配置 (同时匹配路径、by-uuid、UUID、PARTUUID)
    cp -a /etc/fstab /etc/fstab.bak 2>/dev/null || true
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
    ' /etc/fstab > /etc/fstab.tmp && mv /etc/fstab.tmp /etc/fstab

    # 如果是文件型 Swap (如 /swapfile, /swap.img, /var/swap 等)，删除物理文件释放硬盘
    if [[ "$sw_type" == "file" || -f "$clean_path" ]] && [[ ! -b "$clean_path" ]]; then
        rm -f "$clean_path"
        echo -e "${GREEN}已成功卸载并删除物理文件: ${clean_path}${RESET}"
    else
        echo -e "${GREEN}已成功停用 Swap 分区并移除开机自动挂载(含 UUID/PARTUUID): ${clean_path}${RESET}"
    fi

    # 若清理的是云镜像常见的 /swap.img，通过独立高优先级 drop-in 禁用 cloud-init 重建，避免误伤其他 YAML 字段
    if [[ "$clean_path" == "/swap.img" ]] && [ -d /etc/cloud/cloud.cfg.d ]; then
        cat > /etc/cloud/cloud.cfg.d/99-disable-swap.cfg <<'EOF'
swap:
  size: 0
EOF
        echo -e "${CYAN}--> 已写入 /etc/cloud/cloud.cfg.d/99-disable-swap.cfg 防止 cloud-init 重启后重建 /swap.img${RESET}"
    fi
    return 0
}

manage_swap() {
    while true; do
        clear
        echo -e "${CYAN}=================== Swap 虚拟内存综合管理 ===================${RESET}"
        local swap_lines=()
        mapfile -t swap_lines < <(awk 'NR>1 {print $1, $2, int($3/1024), int($4/1024)}' /proc/swaps 2>/dev/null)

        local cur_swappiness
        cur_swappiness=$(sysctl -n vm.swappiness 2>/dev/null || echo "60")
        echo -e " ${BLUE}Swappiness 权重:${RESET} ${WHITE}${cur_swappiness}${RESET} (数值越小越优先使用物理内存)"
        echo -e "${MAGENTA}-------------------------------------------------------------${RESET}"

        if [ ${#swap_lines[@]} -eq 0 ]; then
            echo -e " ${YELLOW}当前状态: 系统中未启用任何 Swap 虚拟内存${RESET}"
        else
            echo -e " ${BLUE}序号  路径名称            类型        总大小      已使用${RESET}"
            local idx=0
            for line in "${swap_lines[@]}"; do
                idx=$((idx+1))
                local s_name s_type s_size s_used
                read -r s_name s_type s_size s_used <<< "$line"
                printf "  ${WHITE}%-4s${RESET} %-19s %-11s ${GREEN}%-11s${RESET} ${YELLOW}%s${RESET}\n" "[${idx}]" "$s_name" "$s_type" "${s_size} MB" "${s_used} MB"
            done
        fi

        echo -e "${MAGENTA}-------------------------------------------------------------${RESET}"
        echo "  1. 创建 / 修改 Swap 容量 (自动清理旧 Swap 文件防叠加)"
        echo "  2. 彻底删除所有 Swap (支持清理系统自带 /swap.img 及分区挂载)"
        echo "  3. 按序号单独删除指定 Swap 项"
        echo "  4. 调整 vm.swappiness 积极度参数 (推荐 VPS 设为 10)"
        echo "  0. 返回上一级"
        echo -e "${MAGENTA}=============================================================${RESET}"
        read -p "请选择操作 [0-4]: " sw_choice

        case "$sw_choice" in
            1)
                echo ""
                read -p "请输入目标 Swap 大小 (单位 MB，如 1024 代表 1GB，输入 0 取消): " swap_size
                swap_size=$(echo "$swap_size" | tr -d '[:space:]')
                if [[ "$swap_size" == "0" || -z "$swap_size" ]]; then
                    continue
                elif [[ ! "$swap_size" =~ ^[0-9]+$ || "$swap_size" -lt 64 ]]; then
                    echo -e "${RED}输入无效！请输入不小于 64 的纯数字 (单位 MB)。${RESET}"
                    sleep 1.5
                    continue
                fi

                # 检查根目录剩余空间 (强制 -P 单行输出防止 LVM 长设备名换行)
                local free_disk_mb
                free_disk_mb=$(df -Pm / | awk 'NR==2 {print $4}')
                free_disk_mb=${free_disk_mb:-0}
                local reclaim_mb=0
                for line in "${swap_lines[@]}"; do
                    local s_name s_type s_size _
                    read -r s_name s_type s_size _ <<< "$line"
                    [[ "$s_type" == "file" ]] && reclaim_mb=$((reclaim_mb + s_size))
                done
                if (( free_disk_mb + reclaim_mb < swap_size + 200 )); then
                    echo -e "${RED}错误：根目录可用磁盘空间不足 (${free_disk_mb} MB)，无法安全分配 ${swap_size} MB 的 Swap！${RESET}"
                    echo "" && read -n 1 -s -r -p "按任意键返回..."
                    continue
                fi

                # 先清理所有现有的 file 类型 Swap (包括 /swapfile, /swap.img 等)，防止双份叠加
                local clean_ok=1
                for line in "${swap_lines[@]}"; do
                    local s_name s_type _ _
                    read -r s_name s_type _ _ <<< "$line"
                    if [[ "$s_type" == "file" ]]; then
                        remove_single_swap_item "$s_name" "$s_type" || { clean_ok=0; break; }
                    fi
                done
                if [[ "$clean_ok" -eq 0 ]]; then
                    echo "" && read -n 1 -s -r -p "按任意键返回..."
                    continue
                fi
                rm -f /swapfile

                # 兼容 Btrfs 文件系统：创建前必须禁用 CoW 属性 (+C)
                local root_fstype
                root_fstype=$(df -PT / | awk 'NR==2 {print $2}')
                if [[ "$root_fstype" == "btrfs" ]]; then
                    echo -e "${CYAN}--> 检测到 Btrfs 文件系统，正在预先禁用 /swapfile 的 CoW 属性...${RESET}"
                    truncate -s 0 /swapfile
                    chattr +C /swapfile 2>/dev/null || true
                fi

                echo -e "${YELLOW}--> 正在使用 dd 分配 ${swap_size} MB 连续磁盘块 (避免文件空洞报错)...${RESET}"
                if dd if=/dev/zero of=/swapfile bs=1M count="$swap_size" status=progress && \
                   chmod 600 /swapfile && \
                   mkswap /swapfile >/dev/null && \
                   swapon /swapfile; then
                    grep -qE "^/swapfile[[:space:]]" /etc/fstab || echo "/swapfile none swap sw 0 0" >> /etc/fstab
                    echo -e "\n${GREEN}Swap 已成功设置为 ${swap_size} MB！当前内存状态：${RESET}"
                    LC_ALL=C free -h
                else
                    rm -f /swapfile
                    echo -e "${RED}Swap 创建或挂载失败！可能是虚拟化架构限制 (如 OpenVZ/LXC 容器不支持宿主机外挂 Swap)。${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..."
                ;;
            2)
                if [ ${#swap_lines[@]} -eq 0 ]; then
                    sed -i '\|/swapfile|d; \|/swap.img|d' /etc/fstab 2>/dev/null || true
                    rm -f /swapfile /swap.img
                    echo -e "${YELLOW}当前没有运行中的 Swap，已顺手清理可能残留的挂载项。${RESET}"
                else
                    read -p "确认要卸载并彻底删除当前全部 ${#swap_lines[@]} 个 Swap 吗？(y/n): " yn
                    if [[ "$yn" =~ ^[Yy]$ ]]; then
                        for line in "${swap_lines[@]}"; do
                            local s_name s_type _ _
                            read -r s_name s_type _ _ <<< "$line"
                            remove_single_swap_item "$s_name" "$s_type"
                        done
                        echo -e "\n${GREEN}全部清理完毕！当前内存状态：${RESET}"
                        LC_ALL=C free -h
                    fi
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..."
                ;;
            3)
                if [ ${#swap_lines[@]} -eq 0 ]; then
                    echo -e "${YELLOW}当前没有任何活跃的 Swap 可供删除。${RESET}"
                    sleep 1.2
                    continue
                fi
                read -p "请输入要删除的 Swap 序号 [1-${#swap_lines[@]}] (输入 0 取消): " del_idx
                if [[ "$del_idx" == "0" || -z "$del_idx" ]]; then
                    continue
                elif [[ "$del_idx" =~ ^[1-9][0-9]*$ ]] && (( del_idx <= ${#swap_lines[@]} )); then
                    local target_line="${swap_lines[$((del_idx-1))]}"
                    local t_name t_type _ _
                    read -r t_name t_type _ _ <<< "$target_line"
                    remove_single_swap_item "$t_name" "$t_type"
                else
                    echo -e "${RED}序号输入无效！${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..."
                ;;
            4)
                read -p "请输入新的 vm.swappiness 值 [0-100，推荐 10，输入回车取消]: " new_swp
                if [[ "$new_swp" =~ ^[0-9]+$ ]] && (( new_swp >= 0 && new_swp <= 100 )); then
                    mkdir -p /etc/sysctl.d
                    echo "vm.swappiness = ${new_swp}" > /etc/sysctl.d/99-swappiness.conf
                    sysctl -w vm.swappiness="$new_swp" >/dev/null 2>&1
                    echo -e "${GREEN}vm.swappiness 已持久化设置为 ${new_swp}！${RESET}"
                elif [[ -n "$new_swp" ]]; then
                    echo -e "${RED}请输入 0 到 100 之间的整数！${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..."
                ;;
            0) return ;;
            *) echo -e "${RED}无效选择${RESET}" && sleep 1 ;;
        esac
    done
}

# 联动辅助：同步切换 E-Shoes 的监听地址栈防止内核禁用 IPv6 后 Shoes 崩溃 (带自动回滚)
sync_shoes_ipv6_stack() {
    local mode="$1" # disable | enable
    if [[ -f "$SHOES_CONF_FILE" ]]; then
        local was_active=0
        systemctl is-active --quiet shoes && was_active=1
        cp -a "$SHOES_CONF_FILE" "${SHOES_CONF_FILE}.bak_ipv6" 2>/dev/null || true

        if [[ "$mode" == "disable" ]] && grep -qE '^[[:space:]]*[^#].*\[::\]:' "$SHOES_CONF_FILE"; then
            sed -i -E '/^[[:space:]]*#/! s/\[::\]:/0.0.0.0:/g' "$SHOES_CONF_FILE"
            if [[ "$was_active" -eq 1 ]]; then
                if systemctl restart shoes >/dev/null 2>&1; then
                    echo -e "${CYAN}--> [联动保护] 已同步将 E-Shoes 监听地址切换为 0.0.0.0 (纯 IPv4) 并重启节点，防止服务 Panic！${RESET}"
                else
                    echo -e "${RED}警告：E-Shoes 重启失败，正在回滚原配置！${RESET}"
                    cp -a "${SHOES_CONF_FILE}.bak_ipv6" "$SHOES_CONF_FILE"
                    systemctl restart shoes >/dev/null 2>&1 || true
                fi
            else
                echo -e "${CYAN}--> [联动保护] 已同步将 E-Shoes 配置切换为 0.0.0.0 (纯 IPv4)。${RESET}"
            fi
        elif [[ "$mode" == "enable" ]] && grep -qE '^[[:space:]]*[^#].*0\.0\.0\.0:' "$SHOES_CONF_FILE"; then
            # 必须确认当前内核确实存在并启用了 IPv6 协议栈，否则绝不切回 [::]
            if [[ ! -d /proc/sys/net/ipv6 ]] || [[ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)" == "1" ]]; then
                echo -e "${YELLOW}--> [联动保护] 当前内核 IPv6 尚未生效 (需重启后加载)，已暂缓切换 E-Shoes 至 [::] 以防 Panic！${RESET}"
                rm -f "${SHOES_CONF_FILE}.bak_ipv6"
                return 0
            fi
            sysctl -w net.ipv6.bindv6only=0 >/dev/null 2>&1 || true
            sed -i -E '/^[[:space:]]*#/! s/0\.0\.0\.0:/[::]:/g' "$SHOES_CONF_FILE"
            if [[ "$was_active" -eq 1 ]]; then
                if systemctl restart shoes >/dev/null 2>&1; then
                    echo -e "${CYAN}--> [联动保护] 已同步将 E-Shoes 恢复为 [::] 双栈监听并刷新节点状态！${RESET}"
                else
                    echo -e "${RED}警告：E-Shoes 双栈重启失败，正在回滚为 0.0.0.0 配置！${RESET}"
                    cp -a "${SHOES_CONF_FILE}.bak_ipv6" "$SHOES_CONF_FILE"
                    systemctl restart shoes >/dev/null 2>&1 || true
                fi
            else
                echo -e "${CYAN}--> [联动保护] 已同步将 E-Shoes 配置恢复为 [::] 双栈监听。${RESET}"
            fi
        fi
        rm -f "${SHOES_CONF_FILE}.bak_ipv6"
        [[ -x /usr/local/bin/shoes-ip-sync ]] && /usr/local/bin/shoes-ip-sync --sync-ip >/dev/null 2>&1 || true
    fi
}

manage_ipv6() {
    while true; do
        clear
        echo -e "${CYAN}================ 系统 IPv6 状态管理 ================${RESET}"
        echo "1. 彻底禁用 IPv6 (加固防恢复版 + 自动同步 Shoes 监听栈)"
        echo "2. 恢复开启 IPv6 (兼容现有 BBR + 自动恢复 Shoes 双栈)"
        echo "0. 返回上一级"
        echo -e "${MAGENTA}----------------------------------------------------${RESET}"
        read -p "请选择操作 [0-2]: " ipv6_choice

        case "$ipv6_choice" in
            1)
                cat > /etc/sysctl.d/99-disable-ipv6.conf <<EOF
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv6.conf.lo.disable_ipv6 = 1
EOF
                sysctl --system > /dev/null 2>&1
                if [ -f /etc/default/grub ]; then
                    cp -a /etc/default/grub /etc/default/grub.bak 2>/dev/null || true
                    if ! grep -q "ipv6.disable=1" /etc/default/grub; then
                        sed -i 's/GRUB_CMDLINE_LINUX_DEFAULT="/GRUB_CMDLINE_LINUX_DEFAULT="ipv6.disable=1 /' /etc/default/grub
                        update-grub > /dev/null 2>&1 || true
                    fi
                fi
                echo "blacklist ipv6" > /etc/modprobe.d/blacklist-ipv6.conf
                sync_shoes_ipv6_stack "disable"
                PUBLIC_IPV6="已禁用"
                echo -e "${GREEN}IPv6 已彻底禁用！${RESET}"
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            2)
                rm -f /etc/sysctl.d/99-disable-ipv6.conf /etc/modprobe.d/blacklist-ipv6.conf
                if [ -f /etc/default/grub ]; then
                    cp -a /etc/default/grub /etc/default/grub.bak 2>/dev/null || true
                    sed -i -E 's/ipv6\.disable=1[[:space:]]*//g' /etc/default/grub
                    update-grub > /dev/null 2>&1 || true
                fi

                if grep -qw "ipv6.disable=1" /proc/cmdline 2>/dev/null || [[ ! -d /proc/sys/net/ipv6 ]]; then
                    echo -e "${YELLOW}--> 已移除系统所有 IPv6 禁用配置 (GRUB / sysctl / modprobe)。${RESET}"
                    echo -e "${RED}注意：本次启动时内核携带了 ipv6.disable=1 参数，IPv6 协议栈尚未加载！${RESET}"
                    echo -e "${CYAN}为防止 E-Shoes 立刻绑定 [::] 导致服务 Panic，暂保持现状；请先重启服务器，重启后再执行一次本选项即可无损恢复双栈！${RESET}"
                else
                    sysctl -w net.ipv6.conf.all.disable_ipv6=0 > /dev/null 2>&1
                    sysctl -w net.ipv6.conf.default.disable_ipv6=0 > /dev/null 2>&1
                    sysctl -w net.ipv6.conf.lo.disable_ipv6=0 > /dev/null 2>&1
                    sysctl -w net.ipv6.bindv6only=0 > /dev/null 2>&1
                    sysctl --system > /dev/null 2>&1
                    sync_shoes_ipv6_stack "enable"
                    PUBLIC_IPV6=$(fetch_v6)
                    echo -e "${GREEN}IPv6 已恢复开启！(当前状态: ${PUBLIC_IPV6})${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            0) return ;;
        esac
    done
}

menu_system_base() {
    while true; do
        clear
        echo -e "${CYAN}================= [1] 系统基础设置 =================${RESET}"
        echo "  1. 修改 系统主机名 (Hostname)"
        echo "  2. 管理 Swap 虚拟内存 (创建 / 修改 / 删除系统自带)"
        echo "  3. 管理 IPv6 状态 (加固禁用 / 恢复)"
        echo "  0. 返回主菜单"
        echo -e "${MAGENTA}====================================================${RESET}"
        read -p "请选择 [0-3]: " choice
        case "$choice" in
            1) setup_hostname ;;
            2) manage_swap ;;
            3) manage_ipv6 ;;
            0) return ;;
            *) echo -e "${RED}无效选择${RESET}" && sleep 1 ;;
        esac
    done
}

# ==========================================
# 模块 2：内核管理 (精准版本解析 + GRUB 层级锁定 + 重启核验清理)
# ==========================================
purge_unused_kernels() {
    local CURRENT_KERNEL CURRENT_BASE CURRENT_MM
    CURRENT_KERNEL=$(uname -r)
    CURRENT_BASE=$(echo "$CURRENT_KERNEL" | grep -oE '^[0-9]+\.[0-9]+\.[0-9]+-[0-9]+' || echo "$CURRENT_KERNEL")
    CURRENT_MM=$(echo "$CURRENT_KERNEL" | grep -oE '^[0-9]+\.[0-9]+' || echo "")

    echo -e "${YELLOW}--> 正在深度扫描并清除所有未在运行的旧内核...${RESET}"
    echo -e "${BLUE}当前受保护的运行中内核: $CURRENT_KERNEL${RESET}"

    local OLD_PACKAGES
    OLD_PACKAGES=$(dpkg -l | awk '$1=="ii" {sub(/:.*/, "", $2); print $2}' \
        | grep -E '^linux-(image|headers|modules|modules-extra|tools|kbuild)-[0-9]' \
        | grep -vF "$CURRENT_KERNEL" \
        | grep -vF "${CURRENT_BASE}-common" \
        | { if [[ -n "$CURRENT_MM" ]]; then grep -vE "^linux-kbuild-${CURRENT_MM}([.-]|$)"; else cat; fi; })

    if [ -n "$OLD_PACKAGES" ]; then
        for pkg in $OLD_PACKAGES; do
            echo -e "发现未运行的内核包，正在安全卸载: ${RED}$pkg${RESET}"
            apt-get "${APT_OPTS[@]}" purge -y "$pkg" > /dev/null 2>&1 || true
        done
    else
        echo -e "${GREEN}没有检测到需要清理的未使用内核。${RESET}"
    fi

    echo -e "${YELLOW}--> 正在执行无用依赖自动清理 (保留用户主动安装的编译工具链)...${RESET}"
    apt-get "${APT_OPTS[@]}" autoremove --purge -y > /dev/null 2>&1 || true
    update-grub 2>/dev/null || true
    echo -e "${GREEN}系统内核保持清洁状态！${RESET}"
}

# 从元包依赖树中递归解析目标真实内核版本号 (加 LC_ALL=C 兼容中文环境，避免 ls -1t 按构建时间误选)
resolve_meta_kernel_version() {
    local meta_pkg="$1"
    local pinned_ver="$2"
    local real_pkg=""

    if [[ -n "$pinned_ver" ]]; then
        real_pkg=$(LC_ALL=C apt-cache depends "${meta_pkg}=${pinned_ver}" 2>/dev/null | awk '/Depends:/ && /linux-image-[0-9]/ {print $2; exit}')
    fi
    if [[ -z "$real_pkg" ]]; then
        real_pkg=$(dpkg-query -W -f='${Depends}\n' "$meta_pkg" 2>/dev/null | tr ',' '\n' | grep -oE 'linux-image-[0-9][^[:space:],|()]+' | head -n 1)
    fi
    # Ubuntu 虚拟化/HWE 元包可能多一层中转 (linux-virtual -> linux-image-virtual -> linux-image-6.x.x-generic)
    if [[ -z "$real_pkg" ]]; then
        local mid_pkg
        mid_pkg=$(dpkg-query -W -f='${Depends}\n' "$meta_pkg" 2>/dev/null | tr ',' '\n' | grep -oE 'linux-image-[a-zA-Z0-9._-]+' | head -n 1)
        if [[ -n "$mid_pkg" ]]; then
            real_pkg=$(dpkg-query -W -f='${Depends}\n' "$mid_pkg" 2>/dev/null | tr ',' '\n' | grep -oE 'linux-image-[0-9][^[:space:],|()]+' | head -n 1)
        fi
    fi

    if [[ -n "$real_pkg" ]]; then
        echo "${real_pkg#linux-image-}" | sed 's/-unsigned$//'
    fi
}

# 精准锁定 GRUB 启动项 (纯 POSIX mawk 兼容，支持单/双引号、层级 submenu 解析、排除 recovery mode、防 grub.d 覆盖)
force_boot_target_kernel() {
    local target_k="$1"
    if [[ -z "$target_k" ]]; then
        target_k=$(ls -1 /boot/vmlinuz-* 2>/dev/null | sed 's|/boot/vmlinuz-||' | sort -V | tail -n 1)
    fi

    if [[ -z "$target_k" || ! -f /etc/default/grub ]]; then
        echo -e "${YELLOW}提示：未检测到目标内核或 GRUB 配置，将使用系统默认引导。${RESET}"
        return 1
    fi

    echo -e "${CYAN}锁定目标引导内核: $target_k${RESET}"
    if grep -qE '^[[:space:]]*GRUB_DEFAULT=' /etc/default/grub; then
        sed -i -E 's/^[[:space:]]*GRUB_DEFAULT=.*/GRUB_DEFAULT=saved/' /etc/default/grub
    else
        echo 'GRUB_DEFAULT=saved' >> /etc/default/grub
    fi
    if [ -d /etc/default/grub.d ]; then
        echo 'GRUB_DEFAULT=saved' > /etc/default/grub.d/99-vps-grub-default.cfg
    fi
    update-grub > /dev/null 2>&1 || true

    if [[ ! -f /boot/grub/grub.cfg ]]; then
        echo -e "${YELLOW}警告：未找到 /boot/grub/grub.cfg，跳过 grub-set-default。${RESET}"
        return 1
    fi

    local grub_target
    grub_target=$(awk -v k="$target_k" '
        function extract_title(line) {
            if (match(line, /\047[^\047]+\047/)) return substr(line, RSTART + 1, RLENGTH - 2)
            if (match(line, /"[^"]+"/)) return substr(line, RSTART + 1, RLENGTH - 2)
            return ""
        }
        {
            if ($0 ~ /^[[:space:]]*submenu[[:space:]]+/) {
                sub_title = extract_title($0)
                sub_depth = depth
                in_sub = 1
            } else if ($0 ~ /^[[:space:]]*menuentry[[:space:]]+/) {
                title = extract_title($0)
                pos = index(title, k)
                if (pos > 0 && tolower(title) !~ /recovery/) {
                    next_ch = substr(title, pos + length(k), 1)
                    if (next_ch == "" || next_ch ~ /[[:space:]]/) {
                        if (in_sub && sub_title != "") print sub_title ">" title
                        else print title
                        exit
                    }
                }
            }
            depth += gsub(/\{/, "{") - gsub(/\}/, "}")
            if (in_sub && depth <= sub_depth) {
                in_sub = 0
                sub_title = ""
            }
        }
    ' /boot/grub/grub.cfg 2>/dev/null)

    if [[ -n "$grub_target" ]]; then
        grub-set-default "$grub_target" 2>/dev/null || true
        echo -e "${GREEN}GRUB 底层引导已精准锁定为: ${grub_target}${RESET}"
        return 0
    else
        echo -e "${RED}警告：未在 grub.cfg 中匹配到内核 (${target_k}) 的菜单项，将按默认顺序引导。${RESET}"
        return 1
    fi
}

manage_kernel() {
    local SYS_ARCH
    SYS_ARCH=$(dpkg --print-architecture)
    local K_ARCH="amd64"
    [[ "$SYS_ARCH" == "arm64" ]] && K_ARCH="arm64"
    local CLOUD_KERNEL_PKG="linux-image-cloud-${K_ARCH}"

    while true; do
        clear
        echo -e "${CYAN}========== [5] 系统内核自适应与强制锁定管理 ==========${RESET}"

        if [ "$OS_ID" == "debian" ]; then
            echo "1. 安装 绝对稳定版云内核 (抓取 Release 源)"
            echo "2. 安装 最新版云内核 (${OS_CODENAME}-backports)"
        elif [ "$OS_ID" == "ubuntu" ]; then
            echo "1. 安装 稳定版虚拟化内核 (linux-virtual)"
            echo "2. 安装 最新版官方 HWE 内核"
        fi

        echo "3. 查看 当前系统已安装的所有内核包"
        echo "4. 深度 清理未使用内核 (卸载非运行中内核)"
        echo "0. 返回主菜单"
        echo -e "${MAGENTA}======================================================${RESET}"
        read -p "请选择 [0-4]: " kernel_choice

        local target_kernel_ver=""
        local install_ok=0

        case "$kernel_choice" in
            1)
                echo -e "${YELLOW}--> 正在处理稳定版内核锁定安装请求...${RESET}"
                apt-get update -y
                if [ "$OS_ID" == "debian" ]; then
                    local EXACT_STABLE_VER
                    EXACT_STABLE_VER=$(LC_ALL=C apt-cache madison "${CLOUD_KERNEL_PKG}" | grep -v "backports" | head -n 1 | awk '{print $3}')
                    if [[ -n "$EXACT_STABLE_VER" ]]; then
                        echo -e "${GREEN}成功抓取到纯净稳定版(含安全更新)包版本号: ${EXACT_STABLE_VER}${RESET}"
                        if LC_ALL=C apt-get "${APT_OPTS[@]}" install -y --reinstall --allow-downgrades "${CLOUD_KERNEL_PKG}=${EXACT_STABLE_VER}"; then
                            target_kernel_ver=$(resolve_meta_kernel_version "${CLOUD_KERNEL_PKG}" "${EXACT_STABLE_VER}")
                            install_ok=1
                        fi
                    else
                        echo -e "${RED}未能精确抓取版本，将尝试基础安装。${RESET}"
                        if LC_ALL=C apt-get "${APT_OPTS[@]}" install -y --reinstall "${CLOUD_KERNEL_PKG}"; then
                            target_kernel_ver=$(resolve_meta_kernel_version "${CLOUD_KERNEL_PKG}" "")
                            install_ok=1
                        fi
                    fi
                else
                    if LC_ALL=C apt-get "${APT_OPTS[@]}" install -y --reinstall linux-virtual; then
                        target_kernel_ver=$(resolve_meta_kernel_version "linux-virtual" "")
                        install_ok=1
                    fi
                fi
                ;;
            2)
                echo -e "${YELLOW}--> 正在处理最新版内核安装请求...${RESET}"
                apt-get update -y
                if [ "$OS_ID" == "debian" ]; then
                    if [ -f "/etc/apt/sources.list.d/${OS_CODENAME}-backports.list" ]; then
                        if LC_ALL=C apt-get "${APT_OPTS[@]}" install -t "${OS_CODENAME}-backports" "${CLOUD_KERNEL_PKG}" -y; then
                            target_kernel_ver=$(resolve_meta_kernel_version "${CLOUD_KERNEL_PKG}" "")
                            install_ok=1
                        fi
                    else
                        echo -e "${YELLOW}当前系统无独立 backports 仓库，直接从主源安装最新云内核...${RESET}"
                        if LC_ALL=C apt-get "${APT_OPTS[@]}" install -y "${CLOUD_KERNEL_PKG}"; then
                            target_kernel_ver=$(resolve_meta_kernel_version "${CLOUD_KERNEL_PKG}" "")
                            install_ok=1
                        fi
                    fi
                else
                    local HWE_PKG="linux-generic-hwe-${OS_VER}"
                    if apt-cache show "$HWE_PKG" >/dev/null 2>&1; then
                        if LC_ALL=C apt-get "${APT_OPTS[@]}" install "$HWE_PKG" -y; then
                            target_kernel_ver=$(resolve_meta_kernel_version "$HWE_PKG" "")
                            install_ok=1
                        fi
                    else
                        if LC_ALL=C apt-get "${APT_OPTS[@]}" install linux-generic -y; then
                            target_kernel_ver=$(resolve_meta_kernel_version "linux-generic" "")
                            install_ok=1
                        fi
                    fi
                fi
                ;;
            3)
                echo -e "${YELLOW}--> 系统当前已安装的内核包列表：${RESET}"
                dpkg --get-selections | grep linux
                echo "" && read -n 1 -s -r -p "按任意键返回..."
                continue
                ;;
            4) purge_unused_kernels; echo "" && read -n 1 -s -r -p "按任意键返回..."; continue ;;
            0)
                KERNEL_VER=$(uname -r)
                TCP_CONG=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
                TCP_QDISC=$(sysctl -n net.core.default_qdisc 2>/dev/null)
                [[ "$TCP_CONG" == "bbr" && "$TCP_QDISC" == "fq" ]] && KERNEL_EXTRA=" [BBR+FQ]" || KERNEL_EXTRA=""
                KERNEL_DISPLAY="${KERNEL_VER}${KERNEL_EXTRA}"
                return
                ;;
            *) echo -e "${RED}无效选择${RESET}"; sleep 1; continue ;;
        esac

        if [[ "$install_ok" -ne 1 ]]; then
            echo -e "${RED}内核安装失败，已中止 GRUB 锁定与重启流程！${RESET}"
            echo "" && read -n 1 -s -r -p "按任意键返回..."
            continue
        fi

        force_boot_target_kernel "$target_kernel_ver"
        # 记录期望启动的目标内核版本，重启后核验匹配才执行清理，防止反向误删新内核
        echo "${target_kernel_ver}" > "/root/.vps_need_autoremove"
        echo -e "\n${GREEN}内核底层锁定策略已应用！重启并核验进入目标内核 (${target_kernel_ver:-自动识别}) 后将自动清理旧内核。${RESET}"
        read -p "是否立即重启服务器以应用新内核？(y/n) " is_reboot
        if [[ "$is_reboot" =~ ^[Yy]$ ]]; then
            echo -e "${RED}系统正在重启...${RESET}"; reboot
        else
            echo "已取消自动重启。"; read -n 1 -s -r -p "按任意键返回..."
        fi
    done
}

check_kernel_cleanup() {
    if [ -f "/root/.vps_need_autoremove" ]; then
        local expected_k cur_k
        expected_k=$(tr -d '[:space:]' < /root/.vps_need_autoremove 2>/dev/null)
        cur_k=$(uname -r)
        clear
        if [[ -n "$expected_k" && "$cur_k" != "$expected_k" ]]; then
            echo -e "${YELLOW}[安全拦截] 检测到当前运行的内核 (${cur_k}) 与上次计划切换的目标内核 (${expected_k}) 不一致！${RESET}"
            echo -e "${YELLOW}可能是尚未重启或 GRUB 引导未切换，已自动跳过旧内核清理以防误删目标内核。${RESET}"
            echo -e "${CYAN}确认已切入目标内核后，可在主菜单 [5 -> 4] 手动清理。${RESET}"
            rm -f "/root/.vps_need_autoremove"
            sleep 3
            return
        fi
        echo -e "${CYAN}[系统维护] 已核验成功切入目标内核 (${cur_k})，正在清理旧内核...${RESET}"
        purge_unused_kernels
        rm -f "/root/.vps_need_autoremove"
        echo -e "${GREEN}系统内核清洁任务完成！${RESET}\n"; sleep 3
    fi
}

# ==============================================
# 模块 3：网络与节点服务 (E-Shoes 无损联动 / Caddy)
# ==============================================
run_eshoes() {
    clear
    echo -e "${CYAN}========= 启动 E-Shoes 代理节点搭建 =========${RESET}"
    echo -e "${YELLOW}--> 正在拉取最新版 E-Shoes 脚本...${RESET}"
    local eshoes_url="https://raw.githubusercontent.com/xtonly/E-Shoes/refs/heads/main/eshoes.sh"
    local tmp_sh="/root/eshoes.sh.tmp"
    local target_sh="/root/eshoes.sh"

    if curl -fsSL -A "Mozilla/5.0" --connect-timeout 8 --max-time 20 "$eshoes_url" -o "$tmp_sh" 2>/dev/null || \
       wget --timeout=15 --tries=2 -qO "$tmp_sh" "$eshoes_url" 2>/dev/null; then
        if [[ -s "$tmp_sh" ]] && head -n 1 "$tmp_sh" | grep -q "^#!/bin/bash"; then
            mv -f "$tmp_sh" "$target_sh"
            # 精准修改默认加密套件常量，兼容 v4.6+ DEFAULT_SS_METHOD 与旧版初始化赋值
            if grep -q '^DEFAULT_SS_METHOD=' "$target_sh"; then
                sed -i 's/^DEFAULT_SS_METHOD=.*/DEFAULT_SS_METHOD="2022-blake3-aes-128-gcm"/' "$target_sh"
            else
                sed -i 's/^[[:space:]]*SS_METHOD="2022-blake3-aes-256-gcm"/        SS_METHOD="2022-blake3-aes-128-gcm"/' "$target_sh"
            fi
            chmod +x "$target_sh"
        else
            rm -f "$tmp_sh"
            echo -e "${RED}拉取到的脚本内容异常或残缺！${RESET}"
        fi
    else
        rm -f "$tmp_sh"
        echo -e "${YELLOW}警告：从 GitHub 拉取最新脚本超时，将尝试运行本地已有副本...${RESET}"
    fi

    if [[ -x "$target_sh" ]]; then
        "$target_sh"
        PUBLIC_IPV4=$(fetch_v4)
        PUBLIC_IPV6=$(fetch_v6)
    else
        echo -e "${RED}错误：本地不存在可用的 /root/eshoes.sh，请检查服务器到 GitHub 的网络！${RESET}"
    fi
    echo "" && read -n 1 -s -r -p "E-Shoes 脚本执行结束，按任意键返回..."
}

check_caddy_installed() { command -v caddy >/dev/null 2>&1; }

check_port_running() {
    local p="$1"
    if ! is_valid_port "$p"; then
        echo -e "${YELLOW}外部/未知${RESET}"
        return
    fi
    if ss -tuln | grep -qE ":${p}[[:space:]]"; then
        echo -e "${GREEN}活跃${RESET}"
    else
        echo -e "${RED}离线${RESET}"
    fi
}

# Caddy 官方 GitHub Release .tar.gz 灾备安装与更新 (官方 GitHub 仅发 tar.gz 不发 .deb)
install_caddy_from_github() {
    local sys_arch latest_ver tmp_dir
    sys_arch=$(dpkg --print-architecture)
    latest_ver=$(get_github_latest_tag "caddyserver/caddy" | sed 's/^v//')
    if [[ -z "$latest_ver" ]]; then
        echo -e "${RED}无法获取 Caddy 最新版本号，请检查网络后重试。${RESET}"
        return 1
    fi

    tmp_dir=$(mktemp -d)
    local dl_url="https://github.com/caddyserver/caddy/releases/download/v${latest_ver}/caddy_${latest_ver}_linux_${sys_arch}.tar.gz"
    echo -e "${YELLOW}--> 正在从 GitHub 下载 Caddy v${latest_ver} (${sys_arch}) 官方二进制包...${RESET}"

    if curl -fsSL -A "Mozilla/5.0" --connect-timeout 10 --max-time 60 "$dl_url" -o "${tmp_dir}/caddy.tar.gz" 2>/dev/null && \
       tar -xzf "${tmp_dir}/caddy.tar.gz" -C "$tmp_dir" caddy 2>/dev/null && \
       [[ -f "${tmp_dir}/caddy" ]]; then
        install -m 755 "${tmp_dir}/caddy" /usr/bin/caddy
        rm -rf "$tmp_dir"
    else
        rm -rf "$tmp_dir"
        echo -e "${RED}Caddy 二进制压缩包下载或解压失败，请检查服务器到 GitHub 的网络！${RESET}"
        return 1
    fi

    # 补齐 caddy 系统用户、配置目录与官方标准 systemd 服务单元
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

# 安全移除 Caddyfile 中指定域名配置块 (POSIX mawk 兼容，支持 domain { 与 domain{ 两种写法)
remove_caddy_domain_block() {
    local dom="$1"
    awk -v dom="$dom" '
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
    ' "$CADDYFILE" > "${CADDYFILE}.tmp" && mv "${CADDYFILE}.tmp" "$CADDYFILE"
}

manage_caddy() {
    sync_caddy_records() {
        if [ -f "$CADDYFILE" ]; then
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

    while true; do
        clear
        echo -e "${CYAN}=============== EasyCaddy 反向代理管理 ===============${RESET}"

        local caddy_ver=""
        if check_caddy_installed; then
            caddy_ver=$(caddy version 2>/dev/null | awk '{print $1}')
            [[ -n "$caddy_ver" ]] && caddy_ver=" (${caddy_ver})"
        fi

        local caddy_status
        caddy_status=$(systemctl is-active caddy 2>/dev/null)
        if [ "$caddy_status" == "active" ]; then
            echo -e " ${BLUE}核心组件:${RESET} ${GREEN}已安装且运行中${WHITE}${caddy_ver}${RESET}"
        elif check_caddy_installed; then
            echo -e " ${BLUE}核心组件:${RESET} ${YELLOW}已安装，但服务未运行${WHITE}${caddy_ver}${RESET}"
        else
            echo -e " ${BLUE}核心组件:${RESET} ${RED}未安装${RESET}"
        fi

        echo -e "${MAGENTA}------------------------------------------------------${RESET}"
        echo "  1. 一键安装 Caddy"
        echo "  2. 配置并启用反向代理 (域名 -> 端口)"
        echo "  3. 查看代理列表与状态 (同步 Caddyfile 真实数据)"
        echo "  4. 删除指定的反向代理配置 (安全模式)"
        echo "  5. 重启 Caddy 服务"
        echo "  6. 更新 Caddy 核心版本"
        echo "  7. 彻底卸载 Caddy"
        echo "  0. 返回上一级"
        echo -e "${MAGENTA}======================================================${RESET}"
        read -p "  请选择操作 [0-7]: " caddy_choice

        case "$caddy_choice" in
            1)
                if ! check_caddy_installed; then
                    echo -e "${YELLOW}--> 正在配置 Caddy 官方 Cloudsmith 源...${RESET}"
                    apt-get update -y && apt-get "${APT_OPTS[@]}" install -y debian-keyring debian-archive-keyring apt-transport-https curl jq gnupg
                    local cloudsmith_ok=0
                    if curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg 2>/dev/null && \
                       [[ -s /usr/share/keyrings/caddy-stable-archive-keyring.gpg ]] && \
                       curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' -o /etc/apt/sources.list.d/caddy-stable.list 2>/dev/null && \
                       apt-get update -y && apt-get "${APT_OPTS[@]}" install -y caddy; then
                        cloudsmith_ok=1
                        echo -e "${GREEN}Caddy 官方源安装成功！${RESET}"
                    else
                        echo -e "${YELLOW}官方源访问受限，立即启动灾备方案：直连 GitHub 拉取官方二进制包...${RESET}"
                        rm -f /etc/apt/sources.list.d/caddy-stable.list /usr/share/keyrings/caddy-stable-archive-keyring.gpg
                        apt-get update -y >/dev/null 2>&1 || true
                        if install_caddy_from_github; then
                            cloudsmith_ok=1
                            echo -e "${GREEN}灾备方案部署完成！Caddy 已成功运行。${RESET}"
                        fi
                    fi

                    if [[ "$cloudsmith_ok" -eq 1 ]] && command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -qi "active"; then
                        ufw allow 80/tcp >/dev/null 2>&1
                        ufw allow 443/tcp >/dev/null 2>&1
                        ufw allow 443/udp >/dev/null 2>&1
                    fi
                else
                    echo -e "${GREEN}Caddy 已安装，无需重复安装。${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            2)
                if ! check_caddy_installed; then
                    echo -e "${RED}请先执行选项 1 安装 Caddy！${RESET}"
                    echo "" && read -n 1 -s -r -p "按任意键返回..."
                    continue
                fi
                read -p "输入域名 (例 nav.example.com): " domain
                read -p "输入上游端口 (1-65535，例 8080): " port
                domain=$(echo "$domain" | tr -d '[:space:]')
                port=$(echo "$port" | tr -d '[:space:]')
                if [[ -n "$domain" && "$domain" != *"{"* && "$domain" != *"}"* ]] && is_valid_port "$port"; then
                    mkdir -p /etc/caddy
                    touch "$CADDYFILE"
                    cp -a "$CADDYFILE" "$BACKUP_CADDYFILE"
                    local upstream="http://127.0.0.1:${port}"

                    remove_caddy_domain_block "$domain"
                    echo -e "\n${domain} {\n    reverse_proxy ${upstream}\n}" >> "$CADDYFILE"
                    systemctl restart caddy

                    if systemctl is-active --quiet caddy; then
                        echo -e "${GREEN}代理已添加并成功生效: ${domain} -> ${upstream}${RESET}"
                    else
                        echo -e "${RED}Caddy 重启失败！正在自动回滚上一份正常配置...${RESET}"
                        cp -a "$BACKUP_CADDYFILE" "$CADDYFILE"
                        systemctl restart caddy
                    fi
                else
                    echo -e "${RED}域名或端口 (1-65535) 格式无效！${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            3)
                sync_caddy_records
                if [ -s "$PROXY_CONFIG_FILE" ]; then
                    local lineno=0
                    while IFS= read -r line; do
                        lineno=$((lineno+1))
                        local port status
                        port=$(echo "$line" | grep -oE ':[0-9]{1,5}$' | tr -d ':')
                        status=$(check_port_running "$port")
                        echo -e "  ${WHITE}${lineno})${RESET} ${line} [上游端口状态：${status}]"
                    done < "$PROXY_CONFIG_FILE"
                else
                    echo -e "${YELLOW}暂无代理记录。请先使用选项 2 添加反向代理。${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            4)
                sync_caddy_records
                if [ -s "$PROXY_CONFIG_FILE" ]; then
                    local lineno=0
                    while IFS= read -r line; do lineno=$((lineno+1)); echo "  ${lineno}) ${line}"; done < "$PROXY_CONFIG_FILE"
                    read -p "输入要删除的编号 (输入 0 取消操作): " proxy_number

                    if [[ "$proxy_number" == "0" ]]; then
                        echo -e "${YELLOW}已取消删除操作。${RESET}"
                    elif [[ "$proxy_number" =~ ^[1-9][0-9]*$ ]] && [ "$proxy_number" -le "$lineno" ]; then
                        local target_domain
                        target_domain=$(sed -n "${proxy_number}p" "$PROXY_CONFIG_FILE" | awk -F' -> ' '{print $1}')
                        if [[ -n "$target_domain" ]]; then
                            cp -a "$CADDYFILE" "$BACKUP_CADDYFILE"
                            remove_caddy_domain_block "$target_domain"
                            if systemctl restart caddy && systemctl is-active --quiet caddy; then
                                echo -e "${GREEN}已成功删除 [ ${target_domain} ] 的反向代理配置并刷新！${RESET}"
                                sync_caddy_records
                            else
                                echo -e "${RED}删除后 Caddy 重启失败，正在自动回滚配置...${RESET}"
                                cp -a "$BACKUP_CADDYFILE" "$CADDYFILE"
                                systemctl restart caddy >/dev/null 2>&1 || true
                            fi
                        fi
                    else
                        echo -e "${RED}无效输入，请输入正确的编号。${RESET}"
                    fi
                else
                    echo -e "${YELLOW}暂无代理记录可删除。${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            5)
                echo -e "${YELLOW}正在重启 Caddy 服务...${RESET}"
                systemctl restart caddy
                if systemctl is-active --quiet caddy; then echo -e "${GREEN}Caddy 服务已成功重启！${RESET}"; else echo -e "${RED}Caddy 重启失败，请检查配置文件格式。${RESET}"; fi
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            6)
                echo -e "${YELLOW}正在检查并更新 Caddy 核心版本...${RESET}"
                if [ -f "/etc/apt/sources.list.d/caddy-stable.list" ] && dpkg -l caddy >/dev/null 2>&1; then
                    apt-get update -y && apt-get "${APT_OPTS[@]}" install --only-upgrade -y caddy
                    systemctl restart caddy
                    echo -e "${GREEN}Caddy 官方源更新执行完毕！${RESET}"
                else
                    echo -e "${BLUE}检测到当前为直装模式，将通过 GitHub 获取最新二进制包...${RESET}"
                    if install_caddy_from_github; then
                        echo -e "${GREEN}Caddy 已更新至最新版本并重启生效！${RESET}"
                    fi
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            7)
                systemctl stop caddy >/dev/null 2>&1 || true
                systemctl disable caddy >/dev/null 2>&1 || true
                apt-get remove --purge -y caddy >/dev/null 2>&1 || true
                rm -f /usr/bin/caddy /etc/systemd/system/caddy.service "$CADDYFILE" "$BACKUP_CADDYFILE" "$PROXY_CONFIG_FILE"
                rm -f /etc/apt/sources.list.d/caddy-stable.list /usr/share/keyrings/caddy-stable-archive-keyring.gpg
                systemctl daemon-reload >/dev/null 2>&1 || true
                echo -e "${GREEN}已彻底卸载 Caddy。${RESET}"
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            0) return ;;
        esac
    done
}

menu_services() {
    while true; do
        clear
        echo -e "${CYAN}================= [2] 网络与节点服务 =================${RESET}"
        echo "  1. 部署 E-Shoes 代理节点 (SS2022/Reality/AnyTLS)"
        echo "  2. 部署 EasyCaddy 反向代理系统"
        echo "  0. 返回主菜单"
        echo -e "${MAGENTA}======================================================${RESET}"
        read -p "请选择: " choice
        case "$choice" in
            1) run_eshoes ;;
            2) manage_caddy ;;
            0) return ;;
            *) echo -e "${RED}无效选择${RESET}" && sleep 1 ;;
        esac
    done
}

# ========================================================
# 模块 4：综合安全防御 (UFW 联动 Shoes / F2B systemd / SSH 防锁死)
# ========================================================
get_current_ssh_port() {
    local port=""
    if systemctl is-active --quiet ssh.socket 2>/dev/null; then
        port=$(systemctl show -p Listen ssh.socket 2>/dev/null | grep -oE ':[0-9]+([[:space:]]|$)' | head -n 1 | tr -d ':[:space:]')
    fi
    if [[ -z "$port" || ! "$port" =~ ^[0-9]+$ ]]; then
        port=$(sshd -T 2>/dev/null | awk 'tolower($1)=="port"{print $2; exit}' | tr -d '\r\n')
    fi
    if [[ -z "$port" || ! "$port" =~ ^[0-9]+$ ]]; then
        port=$(grep -iE "^[[:space:]]*Port[[:space:]]+[0-9]+" /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null | head -n 1 | awk '{print $NF}' | tr -d '\r\n')
    fi
    [[ -z "$port" || ! "$port" =~ ^[0-9]+$ ]] && port=22
    echo "$port"
}

# 支持传入 1 个或多个端口 (改端口过渡期间可同时保护新旧双端口)，并保持 640 root:root 权限
apply_ssh_anti_lockout() {
    local ports_csv=""
    local p
    for p in "$@"; do
        is_valid_port "$p" || continue
        [[ ",${ports_csv}," == *",${p},"* ]] && continue
        ports_csv="${ports_csv:+${ports_csv},}${p}"
    done
    [[ -z "$ports_csv" ]] && return 0

    for file in "/etc/ufw/before.rules" "/etc/ufw/before6.rules"; do
        if [ -f "$file" ]; then
            local chain="ufw-before-input"
            [[ "$file" == *"before6.rules" ]] && chain="ufw6-before-input"
            sed -i '/# === SSH_ANTI_LOCKOUT_START ===/,/# === SSH_ANTI_LOCKOUT_END ===/d' "$file"
            awk -v pcsv="$ports_csv" -v ch="$chain" '
            /^# End required lines/ {
                print $0
                print "# === SSH_ANTI_LOCKOUT_START ==="
                n = split(pcsv, arr, ",")
                for (i = 1; i <= n; i++) {
                    if (arr[i] != "") print "-A " ch " -p tcp --dport " arr[i] " -j ACCEPT"
                }
                print "# === SSH_ANTI_LOCKOUT_END ==="
                next
            }
            { print }
            ' "$file" > "${file}.tmp" && mv "${file}.tmp" "$file"
            chmod 640 "$file" 2>/dev/null || true
            chown root:root "$file" 2>/dev/null || true
        fi
    done
    if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -qi "active"; then
        ufw reload >/dev/null 2>&1 || true
    fi
}

# 写入高优先级 OpenSSH 配置项 (免疫 Match 块陷阱，避免 Port 等累加型指令在多文件重复定义)
set_sshd_option() {
    local key="$1"
    local val="$2"
    if grep -qiE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf([[:space:]]|$)' /etc/ssh/sshd_config 2>/dev/null; then
        mkdir -p /etc/ssh/sshd_config.d
        local dropin="/etc/ssh/sshd_config.d/00-vps-hardening.conf"
        touch "$dropin"
        sed -i -E "/^[[:space:]]*#?[[:space:]]*${key}[[:space:]]+/Id" "$dropin"
        echo "${key} ${val}" >> "$dropin"
        # 移除其他子配置与主文件全局区(Match块之前)的同名冲突有效行，保证全局唯一生效
        for f in /etc/ssh/sshd_config.d/*.conf; do
            [[ -f "$f" && "$f" != "$dropin" ]] || continue
            sed -i -E "/^[[:space:]]*${key}[[:space:]]+/Id" "$f" 2>/dev/null || true
        done
        awk -v k="$key" '
            BEGIN { in_match = 0; lk = tolower(k) }
            /^[[:space:]]*[Mm][Aa][Tt][Cc][Hh][[:space:]]+/ { in_match = 1; print; next }
            !in_match {
                line = $0
                sub(/^[[:space:]]+/, "", line)
                split(line, f, /[[:space:]]+/)
                if (tolower(f[1]) == lk) next
            }
            { print }
        ' /etc/ssh/sshd_config > /etc/ssh/sshd_config.tmp && mv /etc/ssh/sshd_config.tmp /etc/ssh/sshd_config
    else
        awk -v k="$key" -v v="$val" '
            BEGIN { in_match = 0; inserted = 0; lk = tolower(k) }
            /^[[:space:]]*[Mm][Aa][Tt][Cc][Hh][[:space:]]+/ {
                if (!in_match && !inserted) {
                    print k " " v
                    inserted = 1
                }
                in_match = 1
                print
                next
            }
            !in_match {
                line = $0
                sub(/^[[:space:]]+/, "", line)
                split(line, f, /[[:space:]]+/)
                if (tolower(f[1]) == lk) {
                    if (!inserted) {
                        print k " " v
                        inserted = 1
                    }
                    next
                }
            }
            { print }
            END {
                if (!in_match && !inserted) print k " " v
            }
        ' /etc/ssh/sshd_config > /etc/ssh/sshd_config.tmp && mv /etc/ssh/sshd_config.tmp /etc/ssh/sshd_config
    fi
}

# 精准更新 /etc/fail2ban/jail.local 中 [sshd] 段的参数，不误伤其他 jail
update_fail2ban_sshd_option() {
    local key="$1"
    local val="$2"
    local jail_file="/etc/fail2ban/jail.local"
    [[ -f "$jail_file" ]] || return 0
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
        END {
            if (in_sshd && !updated) print k " = " v
        }
    ' "$jail_file" > "${jail_file}.tmp" && mv "${jail_file}.tmp" "$jail_file"
}

manage_ufw() {
    while true; do
        clear
        local ufw_status
        if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -qi "active"; then
            ufw_status="${GREEN}运行中${RESET}"
        else
            ufw_status="${RED}未安装/未启用${RESET}"
        fi
        echo -e "${CYAN}==================== UFW 防火墙管理 ====================${RESET}"
        echo -e " ${BLUE}状态:${RESET} $ufw_status"
        echo -e "${MAGENTA}--------------------------------------------------------${RESET}"
        echo "  1. 一键安装启用 (含 SSH 底层护盾 + 自动放行 E-Shoes)"
        echo "  2. 放行端口 (Allow)"
        echo "  3. 封禁端口 (Deny)"
        echo "  4. 查看与删除规则"
        echo "  5. 彻底卸载 UFW"
        echo "  0. 返回上一级"
        echo -e "${MAGENTA}========================================================${RESET}"
        read -p "  选择: " act
        case "$act" in
            1)
                local CURRENT_SSH_PORT
                CURRENT_SSH_PORT=$(get_current_ssh_port)
                apt-get update -y && apt-get "${APT_OPTS[@]}" install -y ufw
                apply_ssh_anti_lockout "$CURRENT_SSH_PORT"
                ufw default deny incoming && ufw default allow outgoing
                ufw allow "${CURRENT_SSH_PORT}/tcp" comment 'SSH-Port' >/dev/null 2>&1
                ufw allow 80/tcp comment 'HTTP' >/dev/null 2>&1
                ufw allow 443/tcp comment 'HTTPS' >/dev/null 2>&1
                ufw allow 443/udp comment 'QUIC-HTTP3' >/dev/null 2>&1

                # 跨脚本联动：兼容带引号/无引号提取 E-Shoes 节点端口
                if [[ -f "$SHOES_ENV_FILE" ]]; then
                    local sh_ss sh_vl sh_at
                    sh_ss=$(grep '^SS_PORT=' "$SHOES_ENV_FILE" | awk -F'=' '{print $2}' | tr -d "\"' \r\n")
                    sh_vl=$(grep '^VLESS_PORT=' "$SHOES_ENV_FILE" | awk -F'=' '{print $2}' | tr -d "\"' \r\n")
                    sh_at=$(grep '^ANYTLS_PORT=' "$SHOES_ENV_FILE" | awk -F'=' '{print $2}' | tr -d "\"' \r\n")
                    local opened_ports=()
                    for sp in "$sh_ss" "$sh_vl" "$sh_at"; do
                        if is_valid_port "$sp"; then
                            ufw allow "${sp}/tcp" comment 'Shoes-Proxy' >/dev/null 2>&1
                            ufw allow "${sp}/udp" comment 'Shoes-Proxy' >/dev/null 2>&1
                            opened_ports+=("$sp")
                        fi
                    done
                    if [ ${#opened_ports[@]} -gt 0 ]; then
                        echo -e "${CYAN}--> [联动保护] 已自动识别并放行现有 E-Shoes 节点端口 (${opened_ports[*]})！${RESET}"
                    fi
                fi
                if command -v docker >/dev/null 2>&1 && docker ps --format '{{.Names}}' 2>/dev/null | grep -qw "SpeedTest"; then
                    ufw allow 2333/tcp comment 'Docker-SpeedTest' >/dev/null 2>&1
                fi

                ufw --force enable
                echo -e "${GREEN}UFW 已启用，SSH 端口 (${CURRENT_SSH_PORT}) 及业务端口已硬核放行！${RESET}"
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            2) read -p "输入放行端口 (如 8080 或 8080/tcp): " pt; [[ -n "$pt" ]] && ufw allow "$pt"; echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            3) read -p "输入封禁端口: " pt; [[ -n "$pt" ]] && ufw deny "$pt"; echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            4) ufw status numbered; read -p "输入删除编号 (直接回车取消): " num; [[ "$num" =~ ^[0-9]+$ ]] && ufw --force delete "$num"; echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            5) ufw --force disable; apt-get purge -y ufw; echo -e "${GREEN}已卸载。${RESET}"; echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            0) return ;;
        esac
    done
}

manage_fail2ban() {
    while true; do
        clear
        local f2b_status
        if systemctl is-active fail2ban >/dev/null 2>&1; then f2b_status="${GREEN}运行中${RESET}"; else f2b_status="${RED}未安装/未启用${RESET}"; fi
        echo -e "${CYAN}==================== Fail2Ban 防爆破 ====================${RESET}"
        echo -e " ${BLUE}状态:${RESET} $f2b_status"
        echo -e "${MAGENTA}---------------------------------------------------------${RESET}"
        echo "  1. 一键安装启动 (兼容 Debian 12/13 systemd 日志后端 + 自动白名单)"
        echo "  2. 修改 SSH 防爆破参数"
        echo "  3. 解封 IP 列表"
        echo "  4. 彻底卸载 Fail2Ban"
        echo "  0. 返回上一级"
        echo -e "${MAGENTA}=========================================================${RESET}"
        read -p "  选择: " act
        case "$act" in
            1)
                # Debian 12/13 默认无 /var/log/auth.log，必须安装 python3-systemd 并指定 backend = systemd
                apt-get update -y && apt-get "${APT_OPTS[@]}" install -y fail2ban python3-systemd
                local CURRENT_SSH_PORT
                CURRENT_SSH_PORT=$(get_current_ssh_port)
                local JAIL_FILE="/etc/fail2ban/jail.local"
                cat > "$JAIL_FILE" <<EOF
[DEFAULT]
ignoreip = 127.0.0.1/8 ::1
backend = systemd

[sshd]
enabled = true
port = $CURRENT_SSH_PORT
filter = sshd
backend = systemd
maxretry = 5
findtime = 600
bantime = 3600
EOF
                local USER_IP=""
                if [[ -n "$SSH_CLIENT" ]]; then
                    USER_IP=$(echo "$SSH_CLIENT" | awk '{print $1}')
                elif [[ -n "$SSH_CONNECTION" ]]; then
                    USER_IP=$(echo "$SSH_CONNECTION" | awk '{print $1}')
                else
                    USER_IP=$(who -m 2>/dev/null | sed -n 's/.*(\([^)]*\)).*/\1/p' | head -n 1)
                fi
                if is_valid_ip "$USER_IP"; then
                    sed -i "s/^ignoreip.*/& $USER_IP/" "$JAIL_FILE"
                fi
                systemctl enable fail2ban >/dev/null 2>&1
                systemctl restart fail2ban
                if systemctl is-active --quiet fail2ban; then
                    echo -e "${GREEN}Fail2Ban 已成功启用并挂载 systemd 日志后端！${RESET}"
                else
                    echo -e "${RED}Fail2Ban 启动异常，请使用 journalctl -u fail2ban 检查日志。${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            2)
                local JAIL_FILE="/etc/fail2ban/jail.local"
                if [ -f "$JAIL_FILE" ]; then
                    read -p "新最大容错次数 (例 5): " nm; read -p "新封禁时长(秒，例 3600): " nb
                    [[ "$nm" =~ ^[1-9][0-9]*$ ]] && update_fail2ban_sshd_option "maxretry" "$nm"
                    [[ "$nb" =~ ^[1-9][0-9]*$ ]] && update_fail2ban_sshd_option "bantime" "$nb"
                    systemctl restart fail2ban && echo -e "${GREEN}已更新 [sshd] 防爆破参数！${RESET}"
                else
                    echo -e "${RED}请先执行选项 1 安装并初始化 Fail2Ban！${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            3)
                if command -v fail2ban-client >/dev/null 2>&1 && systemctl is-active --quiet fail2ban; then
                    fail2ban-client status sshd
                    read -p "输入解封 IP(直接回车退出): " ip
                    [[ -n "$ip" ]] && fail2ban-client set sshd unbanip "$ip"
                else
                    echo -e "${RED}Fail2Ban 未安装或未运行！${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            4) systemctl stop fail2ban >/dev/null 2>&1; apt-get purge -y fail2ban; rm -f /etc/fail2ban/jail.local; echo -e "${GREEN}Fail2Ban 已彻底卸载。${RESET}"; echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            0) return ;;
        esac
    done
}

manage_ssh() {
    while true; do
        clear
        local CURRENT_SSH_PORT
        CURRENT_SSH_PORT=$(get_current_ssh_port)
        echo -e "${CYAN}==================== SSH 安全配置 ====================${RESET}"
        echo -e " ${BLUE}当前端口:${RESET} ${WHITE}${CURRENT_SSH_PORT}${RESET}"
        echo -e "${MAGENTA}------------------------------------------------------${RESET}"
        echo "  1. 修改登录端口 (兼容 ssh.socket + 双端口护盾防锁死)"
        echo "  2. 自动生成 ED25519 密钥"
        echo "  3. 手动导入公钥"
        echo "  4. 彻底禁用密码登录 (带公钥防锁死校验)"
        echo "  0. 返回上一级"
        echo -e "${MAGENTA}======================================================${RESET}"
        read -p "  选择: " act
        case "$act" in
            1)
                read -p "新端口 (1024-65535): " new_port
                if [[ "$new_port" =~ ^[0-9]+$ && "$new_port" -ge 1024 && "$new_port" -le 65535 ]]; then
                    if ss -tuln | grep -qE ":${new_port}[[:space:]]" && [[ "$new_port" != "$CURRENT_SSH_PORT" ]]; then
                        echo -e "${RED}错误：端口 ${new_port} 已被其他服务占用，请更换其他端口！${RESET}"
                    else
                        # 完整备份所有相关 SSH 配置，确保异常时 100% 原子回滚
                        local bak_dir
                        bak_dir=$(mktemp -d)
                        cp -a /etc/ssh/sshd_config "${bak_dir}/sshd_config"
                        [[ -d /etc/ssh/sshd_config.d ]] && cp -a /etc/ssh/sshd_config.d "${bak_dir}/sshd_config.d"
                        [[ -f /etc/systemd/system/ssh.socket.d/override.conf ]] && cp -a /etc/systemd/system/ssh.socket.d/override.conf "${bak_dir}/ssh_socket_override.conf"

                        # 过渡阶段同时放行旧端口与新端口，绝不提前关闭旧端口
                        if command -v ufw >/dev/null 2>&1; then
                            ufw allow "${new_port}/tcp" comment 'SSH-Port' >/dev/null 2>&1 || true
                        fi
                        apply_ssh_anti_lockout "$CURRENT_SSH_PORT" "$new_port"

                        set_sshd_option "Port" "$new_port"
                        apply_ssh_socket_port "$new_port"

                        local switch_ok=0
                        if restart_ssh_service; then
                            sleep 1
                            if ss -tln 2>/dev/null | grep -qE ":${new_port}[[:space:]]"; then
                                switch_ok=1
                            fi
                        fi

                        if [[ "$switch_ok" -eq 1 ]]; then
                            # 实测新端口已成功监听，再安全收缩护盾并移除旧端口规则
                            apply_ssh_anti_lockout "$new_port"
                            if [[ "$new_port" != "$CURRENT_SSH_PORT" ]] && command -v ufw >/dev/null 2>&1; then
                                ufw delete allow "${CURRENT_SSH_PORT}/tcp" >/dev/null 2>&1 || true
                            fi
                            if [ -f /etc/fail2ban/jail.local ]; then
                                update_fail2ban_sshd_option "port" "$new_port"
                                systemctl restart fail2ban >/dev/null 2>&1 || true
                            fi
                            echo -e "${GREEN}SSH 端口已修改为 ${new_port} 且实测监听正常，防火墙护盾已同步刷新！${RESET}"
                            echo -e "${YELLOW}建议：请新开一个终端窗口测试使用端口 ${new_port} 登录成功后再关闭当前会话。${RESET}"
                        else
                            echo -e "${RED}SSH 重启或新端口 (${new_port}) 监听校验失败！正在全量回滚至原端口 ${CURRENT_SSH_PORT}...${RESET}"
                            cp -a "${bak_dir}/sshd_config" /etc/ssh/sshd_config
                            if [[ -d "${bak_dir}/sshd_config.d" ]]; then
                                rm -rf /etc/ssh/sshd_config.d
                                cp -a "${bak_dir}/sshd_config.d" /etc/ssh/sshd_config.d
                            else
                                rm -rf /etc/ssh/sshd_config.d
                            fi
                            if [[ -f "${bak_dir}/ssh_socket_override.conf" ]]; then
                                mkdir -p /etc/systemd/system/ssh.socket.d
                                cp -a "${bak_dir}/ssh_socket_override.conf" /etc/systemd/system/ssh.socket.d/override.conf
                            else
                                rm -f /etc/systemd/system/ssh.socket.d/override.conf
                            fi
                            restart_ssh_service >/dev/null 2>&1 || true
                            apply_ssh_anti_lockout "$CURRENT_SSH_PORT"
                            if [[ "$new_port" != "$CURRENT_SSH_PORT" ]] && command -v ufw >/dev/null 2>&1; then
                                ufw delete allow "${new_port}/tcp" >/dev/null 2>&1 || true
                            fi
                            echo -e "${YELLOW}已回滚至原 SSH 端口 ${CURRENT_SSH_PORT}。${RESET}"
                        fi
                        rm -rf "$bak_dir"
                    fi
                else
                    echo -e "${RED}端口输入无效！请输入 1024-65535 之间的数字。${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            2)
                local AUTH_FILE="/root/.ssh/authorized_keys"
                local KEY_PATH="/root/.ssh/vps_ed25519_key"
                mkdir -p /root/.ssh && chmod 700 /root/.ssh
                rm -f "${KEY_PATH}" "${KEY_PATH}.pub"
                ssh-keygen -t ed25519 -f "${KEY_PATH}" -N "" -q
                append_authorized_key "$AUTH_FILE" "$(cat "${KEY_PATH}.pub")"
                set_sshd_option "PubkeyAuthentication" "yes"
                restart_ssh_service
                echo -e "\n${RED}请妥善保存以下私钥 (复制全部内容保存为本地文件)：${RESET}\n$(cat "${KEY_PATH}")\n"
                read -p "确认已复制保存私钥？是否立即删除服务器上的私钥副本以提高安全性？(y/n): " del_priv
                if [[ "$del_priv" =~ ^[Yy]$ ]]; then
                    rm -f "${KEY_PATH}"
                    echo -e "${GREEN}已安全清理服务器上的私钥副本 (公钥已写入 authorized_keys)。${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            3)
                local AUTH_FILE="/root/.ssh/authorized_keys"
                read -p "粘贴公钥 (ssh-ed25519 / ssh-rsa / ecdsa-sha2-... 开头): " pk
                if [[ "$pk" =~ ^(ssh-(ed25519|rsa)|ecdsa-sha2-nistp(256|384|521))[[:space:]]+ ]]; then
                    append_authorized_key "$AUTH_FILE" "$pk"
                    set_sshd_option "PubkeyAuthentication" "yes"
                    restart_ssh_service
                    echo -e "${GREEN}公钥导入成功并已启用公钥登录！${RESET}"
                elif [[ -n "$pk" ]]; then
                    echo -e "${RED}公钥格式无效！必须以 ssh-ed25519 / ssh-rsa / ecdsa-sha2-... 开头。${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            4)
                local AUTH_FILE="/root/.ssh/authorized_keys"
                if [[ ! -s "$AUTH_FILE" ]] || ! grep -qE "^(ssh-(ed25519|rsa)|ecdsa-sha2-nistp)" "$AUTH_FILE" 2>/dev/null; then
                    echo -e "${RED}高危拦截：检测到 /root/.ssh/authorized_keys 中没有任何有效 SSH 公钥！${RESET}"
                    echo -e "${YELLOW}请先使用选项 2 或 3 配置密钥并测试免密登录成功后，再禁用密码登录，以免永久失联！${RESET}"
                else
                    set_sshd_option "PubkeyAuthentication" "yes"
                    set_sshd_option "PasswordAuthentication" "no"
                    set_sshd_option "KbdInteractiveAuthentication" "no"
                    if restart_ssh_service; then
                        echo -e "${GREEN}已彻底禁用密码与交互认证登录 (含 cloud-init 子配置覆盖清理)！${RESET}"
                    else
                        echo -e "${RED}SSH 配置校验或重启失败，请运行 sshd -t 排查！${RESET}"
                    fi
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            0) return ;;
        esac
    done
}

menu_security() {
    while true; do
        clear
        echo -e "${CYAN}===================== [4] 综合安全防御 =====================${RESET}"
        echo "  1. 独立管理 UFW 防火墙"
        echo "  2. 独立管理 Fail2Ban 策略"
        echo "  3. 管理 SSH 端口与密钥登录"
        echo "  0. 返回主菜单"
        echo -e "${MAGENTA}============================================================${RESET}"
        read -p "请选择: " choice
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
# [6] 测试与探针
# ==========================================
run_network_tests() {
    while true; do
        clear
        echo -e "${CYAN}============= [6] 综合测试脚本合集 =============${RESET}"
        echo "  1. NodeQuality 综合节点测试"
        echo "  2. IP 质量与欺诈分数查询"
        echo "  3. 流媒体解锁测试 (含 Ins 状态)"
        echo "  4. 流媒体解锁测试 (经典版)"
        echo "  5. 硬盘测速与性能测试 (Aniverse)"
        echo "  6. 综合压测: YABS (性能与网络全能跑分)"
        echo "  7. 基础测试: Bench.sh (经典版信息与测速)"
        echo "  0. 返回上一级"
        echo -e "${MAGENTA}===============================================${RESET}"
        read -p "请选择测试项 [0-7]: " test_choice

        case "$test_choice" in
            1) clear; echo -e "${YELLOW}--> 开始运行...${RESET}"; bash <(curl -fsSL https://run.NodeQuality.com); echo ""; read -n 1 -s -r -p "按任意键返回..." ;;
            2) clear; echo -e "${YELLOW}--> 开始查询...${RESET}"; bash <(curl -fsSL https://Check.Place) -I; echo ""; read -n 1 -s -r -p "按任意键返回..." ;;
            3) clear; echo -e "${YELLOW}--> 开始运行...${RESET}"; bash <(curl -fsSL check.unlock.media); echo ""; read -n 1 -s -r -p "按任意键返回..." ;;
            4) clear; echo -e "${YELLOW}--> 开始运行...${RESET}"; bash <(curl -fsSL https://github.com/1-stream/RegionRestrictionCheck/raw/main/check.sh); echo ""; read -n 1 -s -r -p "按任意键返回..." ;;
            5) clear; echo -e "${YELLOW}--> 开始执行...${RESET}"; wget -qO /tmp/aniverse_a https://github.com/Aniverse/A/raw/i/a && bash /tmp/aniverse_a; rm -f /tmp/aniverse_a; echo ""; read -n 1 -s -r -p "按任意键返回..." ;;
            6) clear; echo -e "${YELLOW}--> 正在运行 YABS 综合性能压测... (耗时较长，请耐心等待)${RESET}"; curl -fsSL yabs.sh | bash; echo ""; read -n 1 -s -r -p "按任意键返回..." ;;
            7) clear; echo -e "${YELLOW}--> 正在运行 Bench.sh...${RESET}"; wget -qO- bench.sh | bash; echo ""; read -n 1 -s -r -p "按任意键返回..." ;;
            0) return ;;
            *) echo -e "${RED}无效的选择！${RESET}" && sleep 1 ;;
        esac
    done
}

set_dns() {
    clear
    echo -e "${CYAN}============= DNS 地址修改工具 =============${RESET}"
    echo "1. Google DNS (8.8.8.8, 8.8.4.4)"
    echo "2. Cloudflare DNS (1.1.1.1, 1.0.0.1)"
    echo "3. 阿里 DNS (223.5.5.5, 223.6.6.6)"
    echo "4. 腾讯 DNS (119.29.29.29, 119.28.28.28)"
    echo "5. 手动输入自定义 DNS"
    echo "6. 恢复默认双栈 DNS (1.1.1.1 / 8.8.8.8 / IPv6)"
    echo "0. 返回上一级"
    echo -e "${MAGENTA}--------------------------------------------${RESET}"
    read -p "请选择 [0-6]: " dns_choice

    local dns_content=""

    case "$dns_choice" in
        1) dns_content="nameserver 8.8.8.8\nnameserver 8.8.4.4" ;;
        2) dns_content="nameserver 1.1.1.1\nnameserver 1.0.0.1" ;;
        3) dns_content="nameserver 223.5.5.5\nnameserver 223.6.6.6" ;;
        4) dns_content="nameserver 119.29.29.29\nnameserver 119.28.28.28" ;;
        5)
            read -p "请输入主 DNS (IPv4/IPv6): " dns1
            read -p "请输入备 DNS (可留空): " dns2
            dns1=$(echo "$dns1" | tr -d '[:space:]')
            dns2=$(echo "$dns2" | tr -d '[:space:]')
            if ! is_valid_ip "$dns1"; then
                echo -e "${RED}主 DNS 地址格式无效！已取消修改以防断网。${RESET}"
                sleep 1.5; return
            fi
            dns_content="nameserver $dns1"
            if [[ -n "$dns2" ]]; then
                if ! is_valid_ip "$dns2"; then
                    echo -e "${RED}备 DNS 地址格式无效！已取消修改。${RESET}"
                    sleep 1.5; return
                fi
                dns_content="${dns_content}\nnameserver $dns2"
            fi
            ;;
        6)
            dns_content="nameserver 1.1.1.1\nnameserver 8.8.8.8\nnameserver 2606:4700:4700::1111\nnameserver 2001:4860:4860::8888"
            ;;
        0) return ;;
        *) echo -e "${RED}无效选择${RESET}"; sleep 1; return ;;
    esac

    if [[ -n "$dns_content" ]]; then
        command -v chattr >/dev/null 2>&1 && chattr -i /etc/resolv.conf 2>/dev/null || true
        cp -a /etc/resolv.conf /etc/resolv.conf.bak 2>/dev/null || true
        [ -L /etc/resolv.conf ] && rm -f /etc/resolv.conf
        echo -e "$dns_content" > /etc/resolv.conf
        echo -e "${GREEN}DNS 配置已成功更新！${RESET}"
        echo -e "${BLUE}当前 /etc/resolv.conf 配置：${RESET}"
        cat /etc/resolv.conf
        if systemctl is-active --quiet systemd-resolved 2>/dev/null || pgrep -x dhclient >/dev/null 2>&1; then
            echo ""
            read -p "检测到系统使用 DHCP/systemd-resolved，是否锁定 /etc/resolv.conf (chattr +i) 防止重启或续租被覆盖？(y/n): " lock_dns
            if [[ "$lock_dns" =~ ^[Yy]$ ]] && command -v chattr >/dev/null 2>&1; then
                chattr +i /etc/resolv.conf 2>/dev/null && echo -e "${GREEN}已锁定 /etc/resolv.conf 防覆盖！${RESET}"
            fi
        fi
    fi
    echo "" && read -n 1 -s -r -p "按任意键返回..."
}

# ==========================================
# [3] 实用工具箱
# ==========================================
manage_tools() {
    while true; do
        clear
        echo -e "${CYAN}================= [3] 实用工具箱 =================${RESET}"
        echo "  1. 测速节点: iperf3 (自定义端口/即开即关)"
        echo "  2. 简易面板: Docker SpeedTest (端口 2333)"
        echo "  3. 网络测速: speedtest (官方 CLI/可选卸载)"
        echo "  4. 动态域名: Cloudflare DDNS (双模智能引擎/卸载)"
        echo "  5. 路由追踪: nexttrace (即时测试/可选卸载)"
        echo "  6. 路由监测: mtr (即时测试/可选卸载)"
        echo "  7. 修改系统 DNS 地址"
        echo "  8. 端口检测: TCPing (即时测试/可选卸载)"
        echo "  9. 路由追踪: e-BestTrace (增强版路由分析)"
        echo "  10. 流量监控: e-Traffic (网卡流量探针)"
        echo "  11. 网络测速: Cloudflare 测速 (容器化/原生版)"
        echo "  0. 返回主菜单"
        echo -e "${MAGENTA}==================================================${RESET}"
        read -p "请选择操作 [0-11]: " tool_choice

        case "$tool_choice" in
            1)
                clear
                echo -e "${CYAN}========= iperf3 测速服务端 =========${RESET}"
                echo "  1. 开启测速模式 (测试完自动关闭)"
                echo "  2. 彻底卸载 iperf3"
                echo "  0. 返回上一级"
                echo -e "${MAGENTA}-------------------------------------${RESET}"
                read -p "请选择: " ip_ch
                if [ "$ip_ch" == "1" ]; then
                    if ! command -v iperf3 &> /dev/null; then
                        echo -e "${YELLOW}--> 正在安装 iperf3...${RESET}"
                        apt-get update -y && apt-get "${APT_OPTS[@]}" install -y iperf3
                    fi
                    read -p "请输入开放端口 (默认 5201): " iperf_port
                    [[ -z "$iperf_port" ]] && iperf_port=5201
                    if ! is_valid_port "$iperf_port"; then
                        echo -e "${RED}端口无效！请输入 1-65535 之间的数字。${RESET}"
                        echo "" && read -n 1 -s -r -p "按任意键返回..."
                        continue
                    fi

                    local ufw_opened=0
                    if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -qi "active"; then
                        ufw allow "${iperf_port}/tcp" >/dev/null 2>&1
                        ufw allow "${iperf_port}/udp" >/dev/null 2>&1
                        ufw_opened=1
                    fi

                    clear
                    echo -e "${GREEN}iperf3 服务端已启动！${RESET}"
                    echo -e "${YELLOW}测速地址: ${WHITE}$PUBLIC_IPV4${RESET}"
                    echo -e "${YELLOW}客户端指令: ${WHITE}iperf3 -c $PUBLIC_IPV4 -p $iperf_port${RESET}"
                    echo -e "${MAGENTA}-------------------------------------${RESET}"
                    echo -e "${CYAN}测速运行中... 输入 [q] / [0] 或按 [Ctrl+C] 停止并自动回收端口${RESET}"

                    iperf3 -s -p "$iperf_port" &
                    local IPERF_PID=$!
                    local iperf_stop=0
                    trap 'iperf_stop=1' INT TERM

                    while [[ "$iperf_stop" -eq 0 ]]; do
                        if ! kill -0 "$IPERF_PID" 2>/dev/null; then
                            break
                        fi
                        local input=""
                        if read -t 1 -n 1 -r input; then
                            if [[ "$input" == "q" || "$input" == "0" ]]; then
                                break
                            fi
                        fi
                    done

                    trap - INT TERM
                    kill "$IPERF_PID" >/dev/null 2>&1 || true
                    wait "$IPERF_PID" 2>/dev/null || true
                    if [[ "$ufw_opened" -eq 1 ]]; then
                        ufw delete allow "${iperf_port}/tcp" >/dev/null 2>&1 || true
                        ufw delete allow "${iperf_port}/udp" >/dev/null 2>&1 || true
                    fi
                    echo -e "\n${GREEN}iperf3 服务已停止，临时开放的端口已安全关闭。${RESET}"
                elif [ "$ip_ch" == "2" ]; then
                    pkill iperf3 >/dev/null 2>&1 || true
                    apt-get -y purge iperf3 && apt-get -y autoremove
                    echo -e "${GREEN}已彻底卸载 iperf3。${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;

            2)
                read -p "1.部署 2.卸载 : " dk_ch
                if [ "$dk_ch" == "1" ]; then
                    if ! command -v docker &> /dev/null; then curl -fsSL https://get.docker.com | bash -s docker; systemctl enable --now docker; fi
                    docker rm -f SpeedTest >/dev/null 2>&1 || true
                    if docker run -idt --restart unless-stopped --name SpeedTest -p 2333:80 langren1353/speedtest; then
                        if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -qi "active"; then
                            ufw allow 2333/tcp comment 'Docker-SpeedTest' >/dev/null 2>&1
                        fi
                        echo -e "${GREEN}部署成功！面板: http://${PUBLIC_IPV4}:2333${RESET}"
                    else
                        echo -e "${RED}SpeedTest 容器启动失败，请检查 Docker 状态或 2333 端口占用！${RESET}"
                    fi
                elif [ "$dk_ch" == "2" ]; then
                    docker rm -f SpeedTest >/dev/null 2>&1 || true
                    if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -qi "active"; then ufw delete allow 2333/tcp >/dev/null 2>&1 || true; fi
                    echo -e "${GREEN}SpeedTest 容器已卸载。${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;

            3)
                clear
                echo -e "${CYAN}========= Speedtest 官方绿色免安装版 =========${RESET}"
                echo "  1. 立即运行测试 (默认 IPv4 优先 / 精准匹配本地节点)"
                echo "  2. 强制使用 IPv6 运行测试"
                echo "  3. 彻底清理历史通过 apt 安装的残留"
                echo "  0. 返回上一级"
                echo -e "${MAGENTA}-------------------------------------${RESET}"
                read -p "请选择: " sp_ch
                if [[ "$sp_ch" == "1" || "$sp_ch" == "2" ]]; then
                    if dpkg -l | grep -qw speedtest; then
                        apt-get purge -y speedtest speedtest-cli >/dev/null 2>&1 || true
                        rm -f /etc/apt/sources.list.d/ookla_speedtest-cli.list
                    fi
                    sed -i '/# === SPEEDTEST_HOSTS_TEMP ===/d' /etc/hosts 2>/dev/null || true

                    echo -e "${YELLOW}--> 正在拉取 Ookla 官方纯净测速核心...${RESET}"
                    local sys_arch dl_url
                    sys_arch=$(uname -m)
                    if [[ "$sys_arch" == "aarch64" || "$sys_arch" == "arm64" ]]; then
                        dl_url="https://install.speedtest.net/app/cli/ookla-speedtest-1.2.0-linux-aarch64.tgz"
                    else
                        dl_url="https://install.speedtest.net/app/cli/ookla-speedtest-1.2.0-linux-x86_64.tgz"
                    fi

                    mkdir -p /root/.vps_speedtest
                    rm -f /root/.vps_speedtest/speedtest.tgz /root/.vps_speedtest/speedtest
                    if curl -fsSL --connect-timeout 8 --max-time 25 "$dl_url" -o /root/.vps_speedtest/speedtest.tgz 2>/dev/null || \
                       wget --timeout=15 -qO /root/.vps_speedtest/speedtest.tgz "$dl_url" 2>/dev/null; then
                        tar -xzf /root/.vps_speedtest/speedtest.tgz -C /root/.vps_speedtest >/dev/null 2>&1 || true
                        chmod +x /root/.vps_speedtest/speedtest 2>/dev/null || true
                    fi

                    clear
                    echo -e "${YELLOW}--> 正在进行网络预热与本地路由锁定...${RESET}"

                    local dns_temp_fixed=0
                    local sp_interrupted=0
                    if grep -q "127.0.0.53" /etc/resolv.conf 2>/dev/null || ! grep -q "^nameserver" /etc/resolv.conf 2>/dev/null; then
                        command -v chattr >/dev/null 2>&1 && chattr -i /etc/resolv.conf 2>/dev/null || true
                        cp -a /etc/resolv.conf /root/.vps_speedtest/resolv.conf.bak 2>/dev/null || true
                        [ -L /etc/resolv.conf ] && readlink /etc/resolv.conf > /root/.vps_speedtest/resolv.symlink && rm -f /etc/resolv.conf
                        echo -e "nameserver 1.1.1.1\nnameserver 8.8.8.8" > /etc/resolv.conf
                        dns_temp_fixed=1
                    fi

                    restore_speedtest_dns() {
                        if [ "$dns_temp_fixed" -eq 1 ]; then
                            if [ -f /root/.vps_speedtest/resolv.symlink ]; then
                                ln -sf "$(cat /root/.vps_speedtest/resolv.symlink)" /etc/resolv.conf 2>/dev/null || true
                            elif [ -f /root/.vps_speedtest/resolv.conf.bak ]; then
                                cp -a /root/.vps_speedtest/resolv.conf.bak /etc/resolv.conf 2>/dev/null || true
                            fi
                            dns_temp_fixed=0
                        fi
                    }
                    trap 'sp_interrupted=1; restore_speedtest_dns' INT TERM

                    local ookla_bind=()
                    local ls_flag="-4"
                    local v4_src v6_src
                    v4_src=$(ip -4 route get 1.1.1.1 2>/dev/null | grep -oP 'src \K\S+' | head -n 1)
                    v6_src=$(ip -6 route get 2606:4700:4700::1111 2>/dev/null | grep -oP 'src \K\S+' | head -n 1)

                    if [[ "$sp_ch" == "1" && -n "$v4_src" ]]; then
                        if [[ "$v4_src" == "$PUBLIC_IPV4" || "$PUBLIC_IPV4" == "无法获取" ]]; then
                            echo -e "${GREEN}--> 已强制锁定本机 IPv4 出口 (${v4_src})，精准匹配本地最近测速节点！${RESET}"
                        else
                            echo -e "${GREEN}--> 已强制锁定本机 IPv4 出口 (公网: ${PUBLIC_IPV4} / 网卡: ${v4_src})，精准匹配本地最近测速节点！${RESET}"
                        fi
                        ookla_bind=(-i "$v4_src")
                        ls_flag="-4"
                    elif [[ "$sp_ch" == "2" ]]; then
                        if [[ -z "$v6_src" ]]; then
                            echo -e "${RED}错误：当前机器未检测到可用的 IPv6 路由出口！${RESET}"
                            restore_speedtest_dns
                            trap - INT TERM
                            echo "" && read -n 1 -s -r -p "按任意键返回..."
                            continue
                        fi
                        echo -e "${GREEN}--> 已强制锁定本机 IPv6 出口 (${PUBLIC_IPV6})！${RESET}"
                        ookla_bind=(-i "$v6_src")
                        ls_flag="-6"
                    fi

                    echo -e "${YELLOW}--> 正在运行官方测速...${RESET}"
                    local official_ok=0
                    if [[ -x /root/.vps_speedtest/speedtest ]] && /root/.vps_speedtest/speedtest --accept-license --accept-gdpr "${ookla_bind[@]}" 2>/root/.vps_speedtest/err.log; then
                        official_ok=1
                    fi

                    if [[ "$official_ok" -eq 0 && "$sp_interrupted" -eq 0 ]]; then
                        echo -e "${YELLOW}--> [智能破盾] 当前 IP 被 Speedtest 主站 WAF 拦截 (403) 或不可用，正在启动【越障直连本地节点引擎】...${RESET}"

                        if ! command -v python3 &>/dev/null; then
                            apt-get update -y >/dev/null 2>&1 && apt-get "${APT_OPTS[@]}" install -y python3 >/dev/null 2>&1
                        fi

                        cat > /root/.vps_speedtest/direct_ookla.py << 'EOF'
import urllib.request, urllib.parse, ssl, json, time, sys, socket, threading, concurrent.futures

ctx = ssl.create_default_context()
ctx.check_hostname = False
ctx.verify_mode = ssl.CERT_NONE

HEADERS = {
    "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
    "Accept": "application/json, text/plain, */*",
    "Accept-Language": "zh-TW,zh;q=0.9,en-US;q=0.8,en;q=0.7",
    "Referer": "https://www.speedtest.net/",
    "Origin": "https://www.speedtest.net"
}

FALLBACK_SERVERS = [
    {"id": "3967", "name": "Taipei", "sponsor": "Chief Telecom", "host": "tp-speedtest.chief.com.tw:8080", "url": "http://tp-speedtest.chief.com.tw:8080/speedtest/upload.php"},
    {"id": "18445", "name": "Taipei", "sponsor": "Chunghwa Mobile", "host": "speedtest.chtm.hinet.net:8080", "url": "http://speedtest.chtm.hinet.net:8080/speedtest/upload.php"},
    {"id": "13506", "name": "Taoyuan", "sponsor": "Taiwan Fixed Network", "host": "tyo-speedtest.tfn.net.tw:8080", "url": "http://tyo-speedtest.tfn.net.tw:8080/speedtest/upload.php"},
    {"id": "28912", "name": "Hong Kong", "sponsor": "FDCServers.net", "host": "lg-hk.fdcservers.net:8080", "url": "http://lg-hk.fdcservers.net:8080/speedtest/upload.php"},
    {"id": "1536", "name": "Hong Kong", "sponsor": "STC", "host": "ookla-speedtest.stc.com.hk:8080", "url": "http://ookla-speedtest.stc.com.hk:8080/speedtest/upload.php"},
    {"id": "48463", "name": "Tokyo", "sponsor": "IPA CyberLab", "host": "speed.coe.ad.jp:8080", "url": "http://speed.coe.ad.jp:8080/speedtest/upload.php"},
    {"id": "13623", "name": "Singapore", "sponsor": "Singtel", "host": "speedtest.singnet.com.sg:8080", "url": "http://speedtest.singnet.com.sg:8080/speedtest/upload.php"},
    {"id": "14236", "name": "Los Angeles, CA", "sponsor": "Frontier", "host": "losangeles.ca.speedtest.frontier.com:8080", "url": "http://losangeles.ca.speedtest.frontier.com:8080/speedtest/upload.php"},
    {"id": "30907", "name": "Frankfurt", "sponsor": "23M GmbH", "host": "speedtest.23m.com:8080", "url": "http://speedtest.23m.com:8080/speedtest/upload.php"}
]

def get_servers():
    for api in [
        "https://www.speedtest.net/api/js/servers?engine=js&limit=10&https_functional=true",
        "https://c.speedtest.net/speedtest-servers-static.php"
    ]:
        try:
            req = urllib.request.Request(api, headers=HEADERS)
            with urllib.request.urlopen(req, timeout=5, context=ctx) as r:
                text = r.read().decode("utf-8", errors="ignore")
                if text.strip().startswith("["):
                    data = json.loads(text)
                    if data: return data[:8]
        except Exception:
            pass
    return FALLBACK_SERVERS

def tcp_ping(host_port):
    host, port = (host_port.split(":") + ["8080"])[:2]
    latencies = []
    for _ in range(3):
        t0 = time.perf_counter()
        try:
            with socket.create_connection((host, int(port)), timeout=1.5):
                latencies.append((time.perf_counter() - t0) * 1000.0)
        except Exception:
            pass
    if not latencies: return 9999.0, 0.0
    avg = sum(latencies) / len(latencies)
    jitter = max(latencies) - min(latencies) if len(latencies) > 1 else 0.1
    return avg, jitter

def run():
    servers = get_servers()
    best = None
    best_ping, best_jitter = 9999.0, 0.0
    for s in servers:
        host = s.get("host") or urllib.parse.urlparse(s.get("url", "")).netloc
        if not host: continue
        p, j = tcp_ping(host)
        if p < best_ping:
            best_ping, best_jitter = p, j
            best = s
            best["host"] = host

    if not best or best_ping >= 9999.0:
        sys.exit(1)

    base_url = best.get("url", f"http://{best['host']}/speedtest/upload.php").rsplit("/", 1)[0]
    lock = threading.Lock()
    dl_bytes = 0
    t_start = time.perf_counter()

    def dl_worker(idx):
        nonlocal dl_bytes
        for rnd in range(4):
            if time.perf_counter() - t_start >= 8.0:
                break
            u = f"{base_url}/random4000x4000.jpg?x={time.time()}_{idx}_{rnd}"
            try:
                req = urllib.request.Request(u, headers=HEADERS)
                with urllib.request.urlopen(req, timeout=8, context=ctx) as resp:
                    while time.perf_counter() - t_start < 8.0:
                        chunk = resp.read(65536)
                        if not chunk:
                            break
                        with lock:
                            dl_bytes += len(chunk)
            except Exception:
                break

    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as ex:
        list(ex.map(dl_worker, range(6)))
    dl_time = max(time.perf_counter() - t_start, 0.1)
    dl_mbps = (dl_bytes * 8) / (dl_time * 1_000_000)

    up_url = best.get("url", f"{base_url}/upload.php")
    up_bytes = 0
    payload = b"0" * (1024 * 1024 * 2)
    t_start = time.perf_counter()

    def up_worker(_):
        nonlocal up_bytes
        while time.perf_counter() - t_start < 6.0:
            try:
                req = urllib.request.Request(up_url, data=payload, headers=HEADERS, method="POST")
                with urllib.request.urlopen(req, timeout=5, context=ctx) as resp:
                    resp.read(128)
                    with lock:
                        up_bytes += len(payload)
            except Exception:
                break

    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as ex:
        list(ex.map(up_worker, range(6)))
    up_time = max(time.perf_counter() - t_start, 0.1)
    up_mbps = (up_bytes * 8) / (up_time * 1_000_000)

    if dl_bytes == 0 and up_bytes == 0:
        sys.exit(1)

    print(f"\n   Speedtest by Ookla (Direct Anti-403 Engine)\n")
    print(f"      Server: {best.get('sponsor')} - {best.get('name')} (id: {best.get('id')})")
    print(f"Idle Latency:   {best_ping:6.2f} ms   (jitter: {best_jitter:.2f}ms)")
    print(f"    Download: {dl_mbps:8.2f} Mbps (data used: {dl_bytes/1048576:.1f} MB)")
    print(f"      Upload: {up_mbps:8.2f} Mbps (data used: {up_bytes/1048576:.1f} MB)\n")

if __name__ == "__main__":
    run()
EOF
                        local direct_ok=0
                        if [[ "$sp_ch" != "2" ]] && python3 /root/.vps_speedtest/direct_ookla.py; then
                            direct_ok=1
                        fi
                        if [[ "$direct_ok" -eq 0 && "$sp_interrupted" -eq 0 ]]; then
                            echo -e "\n${YELLOW}--> [终极容灾] 正在切换至【LibreSpeed 全球测速引擎】...${RESET}"
                            local ls_arch="amd64"
                            [[ "$sys_arch" == "aarch64" || "$sys_arch" == "arm64" ]] && ls_arch="arm64"
                            local ls_ver
                            ls_ver=$(get_github_latest_tag "librespeed/speedtest-cli" | sed 's/^v//')
                            [[ -z "$ls_ver" ]] && ls_ver="1.0.11"
                            local ls_url="https://github.com/librespeed/speedtest-cli/releases/download/v${ls_ver}/librespeed-cli_${ls_ver}_linux_${ls_arch}.tar.gz"
                            if curl -fsSL "$ls_url" | tar xz -C /root/.vps_speedtest >/dev/null 2>&1 && [[ -f /root/.vps_speedtest/librespeed-cli ]]; then
                                chmod +x /root/.vps_speedtest/librespeed-cli
                                /root/.vps_speedtest/librespeed-cli "$ls_flag"
                            else
                                echo -e "${RED}LibreSpeed 测速核心拉取失败，请检查服务器网络！${RESET}"
                            fi
                        fi
                    fi

                    restore_speedtest_dns
                    trap - INT TERM

                    echo -e "${MAGENTA}-------------------------------------${RESET}"
                    read -p "测试完成。是否立即销毁测速核心以保持系统纯净? (y/n): " temp_un
                    if [[ "$temp_un" =~ ^[Yy]$ ]]; then
                        rm -rf /root/.vps_speedtest
                        echo -e "${GREEN}测速核心已无痕销毁，不留任何系统垃圾！${RESET}"
                    fi
                elif [ "$sp_ch" == "3" ]; then
                    apt-get purge -y speedtest speedtest-cli >/dev/null 2>&1 || true
                    rm -f /etc/apt/sources.list.d/ookla_speedtest-cli.list
                    rm -rf /root/.vps_speedtest
                    sed -i '/# === SPEEDTEST_HOSTS_TEMP ===/d' /etc/hosts 2>/dev/null || true
                    apt-get -y autoremove >/dev/null 2>&1 || true
                    hash -r
                    echo -e "${GREEN}已彻底移除系统中所有历史遗留的 Speedtest 残留。${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;

            4)
                clear
                echo -e "${CYAN}========= Cloudflare DDNS 管理 (双模智能引擎) =========${RESET}"
                echo "  1. 部署/更新 DDNS (支持 API / Global + 自动建记录)"
                echo "  2. 立即手动触发一次强制同步并查看详情"
                echo "  3. 彻底卸载 DDNS 任务与缓存"
                echo "  0. 返回上一级"
                echo -e "${MAGENTA}-------------------------------------------------------${RESET}"
                read -p "请选择: " ddns_ch
                if [ "$ddns_ch" == "1" ]; then
                    apt-get update -y >/dev/null 2>&1 && apt-get "${APT_OPTS[@]}" install -y curl jq cron >/dev/null 2>&1
                    systemctl enable --now cron >/dev/null 2>&1 || true
                    read -p "API 密钥 (支持 API Token 如 cfut_... 或 Global API Key): " cf_key
                    read -p "CF 邮箱 (使用 API Token 时可留空，使用 Global Key 必填): " cf_user
                    read -p "根域名 (例如 aivps.net): " cf_zone
                    read -p "完整子域名 (例如 hkt.aivps.net): " cf_host

                    cf_key=$(echo "$cf_key" | tr -d ' <>\r\n')
                    cf_user=$(echo "$cf_user" | tr -d ' \r\n')
                    cf_zone=$(echo "$cf_zone" | tr -d ' \r\n')
                    cf_host=$(echo "$cf_host" | tr -d ' \r\n')

                    if [[ "$cf_key" =~ ^[0-9a-f]{37}$ && -z "$cf_user" ]]; then
                        echo -e "${RED}检测到您输入的是 37 位 Global API Key，必须填写对应的 Cloudflare 账号邮箱！${RESET}"
                    elif [[ -n "$cf_key" && -n "$cf_zone" && -n "$cf_host" ]]; then
                        {
                            echo '#!/bin/bash'
                            echo 'export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"'
                            printf 'CFKEY=%q\n' "$cf_key"
                            printf 'CFUSER=%q\n' "$cf_user"
                            printf 'CFZONE_NAME=%q\n' "$cf_zone"
                            printf 'CFRECORD_NAME=%q\n' "$cf_host"
                            cat <<'EOF'
CFTTL=60
PROXIED=false
IP_FILE="/root/.cf_last_ipv4_${CFRECORD_NAME}"

# 1. 多源保底强制获取本机纯净公网 IPv4 (带 UA 伪装与正则校验)
WAN_IP=""
for url in "https://api-ipv4.ip.sb/ip" "http://ip.sb" "https://api.ipify.org" "https://ipv4.icanhazip.com"; do
    ip=$(curl -s4fL -A "Mozilla/5.0" -m 5 "$url" 2>/dev/null | tr -d '\r\n ')
    if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        WAN_IP="$ip"
        break
    fi
done

if [[ -z "$WAN_IP" ]]; then
    echo -e "\033[1;31m[错误] 无法获取有效的本机公网 IPv4 地址！\033[0m"
    exit 1
fi

# 2. 检查 IP 是否发生变动 (传入 -f 参数时强制更新)
if [[ "$1" != "-f" && -f "$IP_FILE" ]]; then
    OLD_IP=$(cat "$IP_FILE" 2>/dev/null)
    if [[ "$WAN_IP" == "$OLD_IP" ]]; then
        echo -e "\033[1;32m[跳过] IP 未发生变动 ($WAN_IP)\033[0m"
        exit 0
    fi
fi

# 3. 智能识别鉴权模式：37位纯小写十六进制 + 邮箱 = Global API Key；其余均为 Bearer API Token
if [[ "$CFKEY" =~ ^[0-9a-f]{37}$ && -n "$CFUSER" ]]; then
    AUTH_HEADERS=(-H "X-Auth-Email: $CFUSER" -H "X-Auth-Key: $CFKEY")
else
    AUTH_HEADERS=(-H "Authorization: Bearer $CFKEY")
fi

# 4. 获取根域名 Zone ID
ZONE_RESP=$(curl -s4 -m 10 -X GET "https://api.cloudflare.com/client/v4/zones?name=${CFZONE_NAME}" "${AUTH_HEADERS[@]}" -H "Content-Type: application/json")
ZONE_ID=$(echo "$ZONE_RESP" | jq -r '.result[0].id // empty' 2>/dev/null)

if [[ -z "$ZONE_ID" ]]; then
    echo -e "\033[1;31m[错误] 获取 Zone ID 失败！请检查根域名 (${CFZONE_NAME}) 或 API Token 权限是否正确。\033[0m"
    echo "Cloudflare 响应: $(echo "$ZONE_RESP" | jq -c '.errors // .' 2>/dev/null || echo "$ZONE_RESP")"
    exit 1
fi

# 5. 查询子域名 Record ID (若不存在则自动创建 A 记录，存在则直接更新)
REC_RESP=$(curl -s4 -m 10 -X GET "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records?type=A&name=${CFRECORD_NAME}" "${AUTH_HEADERS[@]}" -H "Content-Type: application/json")
RECORD_ID=$(echo "$REC_RESP" | jq -r '.result[0].id // empty' 2>/dev/null)

PAYLOAD="{\"type\":\"A\",\"name\":\"${CFRECORD_NAME}\",\"content\":\"${WAN_IP}\",\"ttl\":${CFTTL},\"proxied\":${PROXIED}}"

if [[ -z "$RECORD_ID" ]]; then
    echo -e "\033[1;33m--> 未检测到现有 A 记录，正在自动创建 [${CFRECORD_NAME}] -> ${WAN_IP} ...\033[0m"
    UPDATE_RESP=$(curl -s4 -m 10 -X POST "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records" "${AUTH_HEADERS[@]}" -H "Content-Type: application/json" --data "$PAYLOAD")
else
    echo -e "\033[1;33m--> 正在更新解析记录 [${CFRECORD_NAME}] -> ${WAN_IP} ...\033[0m"
    UPDATE_RESP=$(curl -s4 -m 10 -X PUT "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records/${RECORD_ID}" "${AUTH_HEADERS[@]}" -H "Content-Type: application/json" --data "$PAYLOAD")
fi

if [[ "$(echo "$UPDATE_RESP" | jq -r '.success // false' 2>/dev/null)" == "true" ]]; then
    echo "$WAN_IP" > "$IP_FILE"
    echo -e "\033[1;32m[成功] DDNS 已同步：${CFRECORD_NAME} -> ${WAN_IP}\033[0m"
else
    echo -e "\033[1;31m[失败] Cloudflare 拒绝更新，错误详情：\033[0m"
    echo "$UPDATE_RESP" | jq -c '.errors // .' 2>/dev/null || echo "$UPDATE_RESP"
    exit 1
fi
EOF
                        } > /root/cf-v4-ddns.sh
                        chmod 700 /root/cf-v4-ddns.sh
                        rm -f /root/.cf-id* /root/.cf-wan* /root/.cf_last_ipv4* 2>/dev/null
                        echo -e "${YELLOW}正在执行强制首次解析...${RESET}"
                        if /root/cf-v4-ddns.sh -f; then
                            (crontab -l 2>/dev/null | grep -v "cf-v4-ddns.sh"; echo "*/2 * * * * /root/cf-v4-ddns.sh >/dev/null 2>&1") | crontab -
                            echo -e "${GREEN}DDNS 部署完成！已挂载每 2 分钟自动检测任务。${RESET}"
                            if [[ -f "$SHOES_ENV_FILE" ]]; then
                                echo -e "${CYAN}提示：检测到本机已安装 E-Shoes，您可在 E-Shoes [3 -> 10 -> 2] 中绑定域名 ${cf_host} 实现换 IP 免重导订阅！${RESET}"
                            fi
                        else
                            echo -e "${RED}首次解析未通过，请根据上方报错信息检查 Token 权限或域名拼写！${RESET}"
                        fi
                    else
                        echo -e "${RED}必填参数不完整，已取消部署。${RESET}"
                    fi
                elif [ "$ddns_ch" == "2" ]; then
                    if [ -f /root/cf-v4-ddns.sh ]; then
                        /root/cf-v4-ddns.sh -f
                    else
                        echo -e "${RED}尚未部署 DDNS 脚本，请先使用选项 1 进行部署。${RESET}"
                    fi
                elif [ "$ddns_ch" == "3" ]; then
                    local remain_cron
                    remain_cron=$(crontab -l 2>/dev/null | grep -v "cf-v4-ddns.sh" || true)
                    if [[ -n "$remain_cron" ]]; then
                        echo "$remain_cron" | crontab -
                    else
                        crontab -r 2>/dev/null || true
                    fi
                    rm -f /root/cf-v4-ddns.sh /root/.cf-id* /root/.cf-wan* /root/.cf_last_ipv4* 2>/dev/null
                    echo -e "${GREEN}DDNS 定时任务、脚本及本地缓存已彻底清理。${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;

            5)
                clear
                echo -e "${CYAN}========= NextTrace 路由追踪 =========${RESET}"
                echo "  1. 运行追踪测试 (测试完可选卸载)"
                echo "  2. 彻底卸载 NextTrace"
                echo "  0. 返回上一级"
                echo -e "${MAGENTA}--------------------------------------${RESET}"
                read -p "请选择: " nt_ch
                if [ "$nt_ch" == "1" ]; then
                    if ! command -v nexttrace &> /dev/null; then
                        echo -e "${YELLOW}--> 正在安装 NextTrace...${RESET}"
                        curl -fsSL nxtrace.org/nt | bash
                    fi
                    read -p "请输入追踪目标 (IP/域名, 默认 8.8.8.8): " nt_target
                    [[ -z "$nt_target" ]] && nt_target="8.8.8.8"
                    nexttrace "$nt_target"
                    echo -e "${MAGENTA}--------------------------------------${RESET}"
                    read -p "测试完成。是否立即卸载 NextTrace? (y/n): " temp_un
                    if [[ "$temp_un" =~ ^[Yy]$ ]]; then
                        rm -f /usr/local/bin/nexttrace
                        echo -e "${GREEN}NextTrace 已移除。${RESET}"
                    fi
                elif [ "$nt_ch" == "2" ]; then
                    rm -f /usr/local/bin/nexttrace
                    echo -e "${GREEN}已卸载。${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;

            6)
                clear
                echo -e "${CYAN}========= MTR 路由监控 =========${RESET}"
                echo "  1. 运行监控测试 (测试完可选卸载)"
                echo "  2. 彻底卸载 MTR"
                echo "  0. 返回上一级"
                echo -e "${MAGENTA}----------------------------------${RESET}"
                read -p "请选择: " mtr_ch
                if [ "$mtr_ch" == "1" ]; then
                    if ! command -v mtr &> /dev/null; then
                        echo -e "${YELLOW}--> 正在安装 MTR...${RESET}"
                        apt-get update -y && apt-get "${APT_OPTS[@]}" install -y mtr
                    fi
                    read -p "请输入监测目标 (IP/域名, 默认 8.8.8.8): " mtr_target
                    [[ -z "$mtr_target" ]] && mtr_target="8.8.8.8"
                    mtr -r -c 10 "$mtr_target"
                    echo -e "${MAGENTA}----------------------------------${RESET}"
                    read -p "测试完成。是否立即卸载 MTR? (y/n): " temp_un
                    if [[ "$temp_un" =~ ^[Yy]$ ]]; then
                        apt-get purge -y mtr && apt-get -y autoremove
                        echo -e "${GREEN}MTR 已移除。${RESET}"
                    fi
                elif [ "$mtr_ch" == "2" ]; then
                    apt-get purge -y mtr && apt-get -y autoremove
                    echo -e "${GREEN}已卸载。${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;

            7) set_dns ;;

            8)
                clear
                echo -e "${CYAN}========= TCPING 端口检测 =========${RESET}"
                echo "  1. 运行端口测试 (测试完可选卸载)"
                echo "  2. 彻底卸载 TCPING"
                echo "  0. 返回上一级"
                echo -e "${MAGENTA}-----------------------------------${RESET}"
                read -p "请选择: " tcping_ch
                if [ "$tcping_ch" == "1" ]; then
                    if ! command -v tcping &> /dev/null; then
                        echo -e "${YELLOW}--> 正在自动获取最新版 TCPING...${RESET}"
                        local sys_arch tcp_arch tcp_ver
                        sys_arch=$(uname -m)
                        tcp_arch="amd64"
                        [[ "$sys_arch" == "aarch64" || "$sys_arch" == "arm64" ]] && tcp_arch="arm64"
                        tcp_ver=$(get_github_latest_tag "pouriyajamshidi/tcping" | sed 's/^v//')

                        local success=0
                        local tmp_tcp="/tmp/tcping_dl"
                        rm -rf "$tmp_tcp" && mkdir -p "$tmp_tcp"

                        # 优先使用官方 latest 直链 (零 API 限流风险)，再叠加版本号兜底
                        local url_list=(
                            "https://github.com/pouriyajamshidi/tcping/releases/latest/download/tcping-linux-${tcp_arch}-static.tar.gz"
                            "https://github.com/pouriyajamshidi/tcping/releases/latest/download/tcping-linux-${tcp_arch}-dynamic.tar.gz"
                        )
                        if [[ -n "$tcp_ver" ]]; then
                            url_list+=(
                                "https://github.com/pouriyajamshidi/tcping/releases/download/v${tcp_ver}/tcping-linux-${tcp_arch}-static.tar.gz"
                                "https://github.com/pouriyajamshidi/tcping/releases/download/v${tcp_ver}/tcping-linux-${tcp_arch}-dynamic.tar.gz"
                            )
                        fi

                        for u in "${url_list[@]}"; do
                            if curl -fsSL -A "Mozilla/5.0" -m 15 "$u" -o "${tmp_tcp}/tcping.tar.gz" 2>/dev/null && tar -xzf "${tmp_tcp}/tcping.tar.gz" -C "$tmp_tcp" 2>/dev/null; then
                                local found_tcp
                                found_tcp=$(find "$tmp_tcp" -maxdepth 2 -type f -name "tcping" | head -n 1)
                                if [[ -n "$found_tcp" ]]; then
                                    install -m 755 "$found_tcp" /usr/local/bin/tcping
                                    if /usr/local/bin/tcping -v >/dev/null 2>&1; then
                                        success=1
                                        echo -e "${GREEN}--> TCPING 二进制文件获取并校验成功！${RESET}"
                                        break
                                    fi
                                    rm -f /usr/local/bin/tcping
                                fi
                            fi
                        done
                        rm -rf "$tmp_tcp"

                        if [ "$success" -eq 0 ]; then
                            echo -e "${RED}安装失败：无法从 GitHub 下载有效的 TCPING 二进制包，请检查服务器网络！${RESET}"
                            read -n 1 -s -r -p "按任意键返回..."
                            continue
                        fi
                    fi

                    read -p "请输入监测目标 (IP/域名, 默认 8.8.8.8): " tcp_target
                    [[ -z "$tcp_target" ]] && tcp_target="8.8.8.8"
                    read -p "请输入监测端口 (默认 443): " tcp_port
                    [[ -z "$tcp_port" ]] && tcp_port=443
                    if ! is_valid_port "$tcp_port"; then
                        echo -e "${RED}端口格式无效！请输入 1-65535 之间的数字。${RESET}"
                        read -n 1 -s -r -p "按任意键返回..."
                        continue
                    fi
                    echo -e "${YELLOW}提示: 测速运行中... 请随时按 Ctrl+C 结束测试${RESET}"
                    # 隔离 SIGINT，确保按 Ctrl+C 只终止 tcping 而不杀退外层管理脚本
                    trap '' INT
                    ( trap - INT; exec tcping "$tcp_target" "$tcp_port" )
                    trap - INT

                    echo -e "\n${MAGENTA}-----------------------------------${RESET}"
                    read -p "测试完成。是否立即彻底卸载 TCPING 以保持系统纯洁? (y/n): " temp_un
                    if [[ "$temp_un" =~ ^[Yy]$ ]]; then rm -f /usr/local/bin/tcping; echo -e "${GREEN}TCPING 已安全移除。${RESET}"; fi
                elif [ "$tcping_ch" == "2" ]; then
                    rm -f /usr/local/bin/tcping
                    echo -e "${GREEN}已彻底卸载 TCPING。${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;

            9)
                clear
                echo -e "${CYAN}========= e-BestTrace 路由追踪 =========${RESET}"
                echo -e "${YELLOW}--> 正在拉取并运行 e-BestTrace...${RESET}"
                if curl -fsSL --connect-timeout 8 --max-time 20 "https://raw.githubusercontent.com/xtonly/e-BestTrace/refs/heads/main/e-BestTrace.sh" -o /root/e-BestTrace.sh.tmp && \
                   [[ -s /root/e-BestTrace.sh.tmp ]] && head -n 1 /root/e-BestTrace.sh.tmp | grep -q "^#!"; then
                    mv -f /root/e-BestTrace.sh.tmp /root/e-BestTrace.sh && chmod +x /root/e-BestTrace.sh
                else
                    rm -f /root/e-BestTrace.sh.tmp
                fi
                if [[ -x /root/e-BestTrace.sh ]]; then
                    /root/e-BestTrace.sh
                else
                    echo -e "${RED}拉取 e-BestTrace 脚本失败，请检查网络！${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;

            10)
                clear
                echo -e "${CYAN}========= e-Traffic 流量监控 =========${RESET}"
                echo -e "${YELLOW}--> 正在拉取并运行 e-Traffic...${RESET}"
                if curl -fsSL --connect-timeout 8 --max-time 20 "https://raw.githubusercontent.com/xtonly/e-Traffic/refs/heads/main/eTraffic.sh" -o /root/eTraffic.sh.tmp && \
                   [[ -s /root/eTraffic.sh.tmp ]] && head -n 1 /root/eTraffic.sh.tmp | grep -q "^#!"; then
                    mv -f /root/eTraffic.sh.tmp /root/eTraffic.sh && chmod +x /root/eTraffic.sh
                else
                    rm -f /root/eTraffic.sh.tmp
                fi
                if [[ -x /root/eTraffic.sh ]]; then
                    /root/eTraffic.sh
                else
                    echo -e "${RED}拉取 e-Traffic 脚本失败，请检查网络！${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;

            11)
                clear
                echo -e "${CYAN}================= Cloudflare 测速模块 =================${RESET}"
                echo "  1. 容器无痕运行 CLI 版 (纯 Rust 静态编译，绝对纯净)"
                echo "  2. 原生 Bash 极速跑流 (伪装 UA 绕过 CF 拦截拉取)"
                echo "  0. 返回上一级"
                echo -e "${MAGENTA}-------------------------------------------------------${RESET}"
                read -p "请选择: " cfspeed_ch

                if [ "$cfspeed_ch" == "1" ]; then
                    if ! command -v docker &> /dev/null; then
                        echo -e "${RED}提示：未检测到 Docker 环境！${RESET}"
                        echo -e "${YELLOW}请先在主菜单【7】中部署 Docker，或选择选项 2 进行原生测速。${RESET}"
                        echo "" && read -n 1 -s -r -p "按任意键返回..."
                    else
                        echo -e "${YELLOW}--> 正在启动临时 Alpine 容器执行测速 (已启用 Host 网络直通与 DNS 加固)... (按 Ctrl+C 随时终止/返回)${RESET}"
                        trap '' INT
                        ( trap - INT; exec docker run --rm -it --net=host --dns=1.1.1.1 --dns=8.8.8.8 alpine sh -c 'apk add --no-cache curl tar xz >/dev/null 2>&1 && echo "--> 正在拉取 cloudflare-speed-cli 核心..." && arch=$(uname -m) && if [ "$arch" = "aarch64" ] || [ "$arch" = "arm64" ]; then file="cloudflare-speed-cli-aarch64-unknown-linux-musl.tar.xz"; else file="cloudflare-speed-cli-x86_64-unknown-linux-musl.tar.xz"; fi && mkdir -p cf-cli && curl -fsSL "https://github.com/kavehtehrani/cloudflare-speed-cli/releases/latest/download/$file" | tar xJ -C cf-cli && clear && BIN=$(find cf-cli -type f -name "cloudflare-speed-cli" | head -n 1) && chmod +x "$BIN" && exec "$BIN"' )
                        trap - INT
                        echo -e "\n${GREEN}测速完毕！临时容器已销毁，宿主机保持绝对纯净。${RESET}"
                        echo "" && read -n 1 -s -r -p "按任意键返回..."
                    fi
                elif [ "$cfspeed_ch" == "2" ]; then
                    echo -e "${YELLOW}--> 正在向 Cloudflare 边缘节点请求 100MB 测速文件...${RESET}"
                    echo -e "${BLUE}提示: 已伪装浏览器 User-Agent 并启用 HTTP 状态校验${RESET}"
                    local cf_stat
                    if cf_stat=$(curl -f -A "Mozilla/5.0 (Windows NT 10.0; Win64; x64)" -H "Referer: https://speed.cloudflare.com/" -# -w "%{speed_download} %{time_total}" -o /dev/null "https://speed.cloudflare.com/__down?bytes=100000000"); then
                        echo "$cf_stat" | awk '{printf "\n==================================\n平均速度: %.2f MB/s (%.2f Mbps)\n总耗时: %.2f 秒\n==================================\n", $1/1048576, ($1*8)/1000000, $2}'
                        echo -e "${GREEN}下载跑流测试完成！${RESET}"
                    else
                        echo -e "\n${RED}请求失败：当前 IP 可能被 Cloudflare 限流/拦截 (403) 或网络中断！${RESET}"
                    fi
                    echo "" && read -n 1 -s -r -p "按任意键返回..."
                fi
                continue ;;

            0) return ;;
            *) echo -e "${RED}无效的选择！${RESET}" && sleep 1 ;;
        esac
    done
}

# ==========================================
# [7] Docker 引擎与容器综合管理
# ==========================================
install_docker() {
    while true; do
        clear
        echo -e "${CYAN}============ Docker 引擎部署与卸载 ============${RESET}"
        echo "  1. 部署 Docker 引擎 (官方源)"
        echo "  2. 强行更新最新版本并重置配置"
        echo "  3. 彻底卸载 Docker 及清理所有容器数据"
        echo "  0. 返回上一级"
        echo -e "${MAGENTA}-----------------------------------------------${RESET}"
        read -p "请选择 [0-3]: " docker_ch

        case "$docker_ch" in
            1)
                if ! command -v docker &> /dev/null; then
                    echo -e "${YELLOW}--> 正在尝试从官方源安装 Docker...${RESET}"
                    if curl -fsSL https://get.docker.com | bash -s docker; then
                        systemctl enable --now docker
                        echo -e "${GREEN}Docker 安装完成！${RESET}"
                    else
                        echo -e "${YELLOW}--> 官方源访问超时，正在尝试切换至阿里云镜像源...${RESET}"
                        if curl -fsSL https://get.docker.com | bash -s docker --mirror Aliyun; then
                            systemctl enable --now docker
                            echo -e "${GREEN}Docker (阿里云源) 安装完成！${RESET}"
                        else
                            echo -e "${RED}Docker 安装彻底失败，请检查服务器网络！${RESET}"
                        fi
                    fi
                else
                    echo -e "${GREEN}检测到 Docker 已安装。如果需要修复或更新，请使用选项 2。${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            2)
                echo -e "${YELLOW}--> 正在强行更新 Docker 引擎...${RESET}"
                if command -v docker &> /dev/null; then
                    apt-get update -y && apt-get "${APT_OPTS[@]}" install -y --only-upgrade docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
                else
                    curl -fsSL https://get.docker.com | bash -s docker
                fi
                echo -e "${YELLOW}--> 正在清理旧配置及冲突设置...${RESET}"
                systemctl stop docker >/dev/null 2>&1 || true
                if [ -f /etc/docker/daemon.json ]; then
                    mv /etc/docker/daemon.json "/etc/docker/daemon.json.bak_$(date +%s)"
                    echo -e "${BLUE}已备份旧的 daemon.json。${RESET}"
                fi
                mkdir -p /etc/docker; echo "{}" > /etc/docker/daemon.json
                if [ -d /etc/systemd/system/docker.service.d ]; then
                    rm -rf /etc/systemd/system/docker.service.d/
                    echo -e "${BLUE}已清理 systemd 级别的 docker 服务覆盖配置。${RESET}"
                fi
                systemctl daemon-reload && systemctl enable docker && systemctl start docker
                echo -e "${GREEN}Docker 更新并重置完成！${RESET}"
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            3)
                echo -e "${RED}警告：这将卸载 Docker 引擎，并删除所有本地容器、镜像、卷和网络配置！${RESET}"
                read -p "确认要彻底卸载吗？(y/n): " confirm_un
                if [[ "$confirm_un" =~ ^[Yy]$ ]]; then
                    echo -e "${YELLOW}--> 正在卸载 Docker...${RESET}"
                    systemctl stop docker >/dev/null 2>&1 || true
                    systemctl stop docker.socket >/dev/null 2>&1 || true
                    apt-get purge -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin docker-ce-rootless-extras
                    rm -rf /var/lib/docker /var/lib/containerd /etc/docker /etc/systemd/system/docker.service.d
                    apt-get autoremove -y
                    echo -e "${GREEN}Docker 已彻底卸载，系统已清理干净。${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            0) return ;;
        esac
    done
}

menu_docker_containers() {
    while true; do
        clear
        echo -e "${CYAN}================ 容器操作管理 ================${RESET}"
        if ! command -v docker &>/dev/null; then echo -e "${RED}未检测到 Docker，请先安装！${RESET}"; sleep 2; return; fi
        echo -e "  ${YELLOW}--> 当前运行的容器列表：${RESET}"
        docker ps --format "table {{.ID}}\t{{.Names}}\t{{.Status}}"
        echo -e "${MAGENTA}----------------------------------------------${RESET}"
        echo "  1. 启动指定容器"
        echo "  2. 停止指定容器"
        echo "  3. 重启指定容器"
        echo "  4. 彻底删除容器 (支持多选)"
        echo "  5. 进入容器 (exec bash)"
        echo "  6. 查看容器日志 (logs)"
        echo "  7. 平滑更新容器镜像 (保留配置拉取最新)"
        echo "  0. 返回上一级"
        echo -e "${MAGENTA}==============================================${RESET}"
        read -p "请选择操作 [0-7]: " c_choice

        case "$c_choice" in
            1) docker ps -a --format "table {{.ID}}\t{{.Names}}\t{{.Status}}"; read -p "输入要启动的容器ID(多选空格分隔): " cids; if [[ -n "$cids" ]]; then set -f; docker start $cids && echo -e "${GREEN}启动成功！${RESET}"; set +f; fi; read -n 1 -s -r -p "按任意键返回..." ;;
            2) read -p "输入要停止的容器ID(多选空格分隔): " cids; if [[ -n "$cids" ]]; then set -f; docker stop $cids && echo -e "${GREEN}已停止！${RESET}"; set +f; fi; read -n 1 -s -r -p "按任意键返回..." ;;
            3) read -p "输入要重启的容器ID(多选空格分隔): " cids; if [[ -n "$cids" ]]; then set -f; docker restart $cids && echo -e "${GREEN}已重启！${RESET}"; set +f; fi; read -n 1 -s -r -p "按任意键返回..." ;;
            4) docker ps -a --format "table {{.ID}}\t{{.Names}}\t{{.Status}}"; read -p "输入要删除的容器ID(多选空格分隔): " cids; if [[ -n "$cids" ]]; then set -f; docker rm -f $cids && echo -e "${GREEN}已删除！${RESET}"; set +f; fi; read -n 1 -s -r -p "按任意键返回..." ;;
            5) read -p "输入容器名称或ID: " cname; [[ -n "$cname" ]] && { docker exec -it "$cname" /bin/bash || docker exec -it "$cname" /bin/sh; }; ;;
            6) docker ps -a --format "table {{.ID}}\t{{.Names}}\t{{.Status}}"; read -p "输入容器名称或ID: " cname; [[ -n "$cname" ]] && docker logs --tail 200 "$cname"; echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            7)
                docker ps -a --format "table {{.ID}}\t{{.Names}}\t{{.Image}}\t{{.Status}}"
                read -p "请输入要更新的容器ID或名称: " CONTAINER_ID
                local CID
                CID=$(docker ps -aq --filter "id=$CONTAINER_ID" | head -n 1)
                [[ -z "$CID" ]] && CID=$(docker ps -aq --filter "name=^/${CONTAINER_ID}$" | head -n 1)
                if [ -n "$CID" ]; then
                    local CNAME IMAGE OLD_IMAGE_ID IMAGE_TO_PULL NEW_IMAGE_ID ORIG_CMD
                    CNAME=$(docker inspect --format='{{.Name}}' "$CID" | sed 's#^/##')
                    IMAGE=$(docker inspect --format='{{.Config.Image}}' "$CID")
                    OLD_IMAGE_ID=$(docker inspect --format='{{.Image}}' "$CID")
                    echo -e "${GREEN}选中容器: $CNAME (当前镜像: $IMAGE)${RESET}"
                    IMAGE_TO_PULL="${IMAGE}"
                    [[ "$IMAGE" != *:* && "$IMAGE" != *@* ]] && IMAGE_TO_PULL="${IMAGE}:latest"

                    echo -e "${YELLOW}--> 正在拉取最新镜像 $IMAGE_TO_PULL...${RESET}"
                    if docker pull "$IMAGE_TO_PULL"; then
                        NEW_IMAGE_ID=$(docker image inspect --format='{{.Id}}' "$IMAGE_TO_PULL" 2>/dev/null)
                        if [[ -n "$NEW_IMAGE_ID" && "$NEW_IMAGE_ID" == "$OLD_IMAGE_ID" ]]; then
                            echo -e "${GREEN}镜像已是最新，无需重建容器！${RESET}"
                        else
                            echo -e "${YELLOW}--> 提取原始启动参数并无损重建容器...${RESET}"
                            ORIG_CMD=$(docker run --rm -v /var/run/docker.sock:/var/run/docker.sock assaflavie/runlike "$CID" 2>/dev/null)
                            if [[ "$ORIG_CMD" == "docker run "* ]]; then
                                docker rm -f "${CNAME}_bak_tmp" >/dev/null 2>&1 || true
                                docker stop "$CID" >/dev/null 2>&1 || true
                                if docker rename "$CNAME" "${CNAME}_bak_tmp" >/dev/null 2>&1; then
                                    if eval "$ORIG_CMD"; then
                                        docker rm -f "${CNAME}_bak_tmp" >/dev/null 2>&1 || true
                                        docker rmi "$OLD_IMAGE_ID" >/dev/null 2>&1 || true
                                        echo -e "${GREEN}✅ 容器 $CNAME 平滑更新并重启成功！${RESET}"
                                    else
                                        echo -e "${RED}新容器启动失败，正在清理失败实例并自动恢复原容器...${RESET}"
                                        docker rm -f "$CNAME" >/dev/null 2>&1 || true
                                        docker rename "${CNAME}_bak_tmp" "$CNAME" >/dev/null 2>&1 || true
                                        docker start "$CNAME" >/dev/null 2>&1 || true
                                    fi
                                else
                                    echo -e "${RED}重命名原容器失败，已重新启动原容器！${RESET}"
                                    docker start "$CID" >/dev/null 2>&1 || true
                                fi
                            else
                                echo -e "${RED}提取容器启动参数失败，已保留原容器运行。${RESET}"
                            fi
                            docker rmi -f assaflavie/runlike >/dev/null 2>&1 || true
                        fi
                    else
                        echo -e "${RED}拉取新镜像失败，原容器未受影响！${RESET}"
                    fi
                else
                    echo -e "${RED}未找到对应的容器！${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..."
                ;;
            0) return ;;
        esac
    done
}

menu_docker_images() {
    while true; do
        clear
        echo -e "${CYAN}================ 镜像与清理管理 ================${RESET}"
        if ! command -v docker &>/dev/null; then echo -e "${RED}未检测到 Docker，请先安装！${RESET}"; sleep 2; return; fi
        echo -e "  ${YELLOW}--> 本地镜像列表：${RESET}"
        docker images --format "table {{.ID}}\t{{.Repository}}\t{{.Tag}}\t{{.Size}}"
        echo -e "${MAGENTA}------------------------------------------------${RESET}"
        echo "  1. 删除指定镜像"
        echo "  2. 深度清理 (删除所有未被使用的镜像/容器/卷)"
        echo "  0. 返回上一级"
        echo -e "${MAGENTA}================================================${RESET}"
        read -p "请选择操作 [0-2]: " i_choice

        case "$i_choice" in
            1) read -p "请输入要删除的镜像ID(多选空格分隔): " iids; if [[ -n "$iids" ]]; then set -f; docker rmi -f $iids && echo -e "${GREEN}已删除！${RESET}"; set +f; fi; read -n 1 -s -r -p "按任意键返回..." ;;
            2)
                echo -e "${RED}警告：这将删除所有停用的容器、未被使用的网络、无用的镜像以及构建缓存！${RESET}"
                read -p "确认执行? (y/n): " cf
                if [[ "$cf" =~ ^[Yy]$ ]]; then
                    docker system prune -a --volumes -f
                    echo -e "${GREEN}清理完成！系统空间已释放。${RESET}"
                fi
                read -n 1 -s -r -p "按任意键返回..." ;;
            0) return ;;
        esac
    done
}

menu_docker_config() {
    while true; do
        clear
        echo -e "${CYAN}============ 高级网络配置 (加速与 IPv6) ============${RESET}"
        if ! command -v docker &>/dev/null; then echo -e "${RED}未检测到 Docker，请先安装！${RESET}"; sleep 2; return; fi

        local daemon_file="/etc/docker/daemon.json"
        local current_mirrors=""
        local ipv6_status="false"
        if [ -f "$daemon_file" ]; then
            current_mirrors=$(jq -r '.["registry-mirrors"] // [] | join("\n    ")' "$daemon_file" 2>/dev/null)
            ipv6_status=$(jq -r '.ipv6 // false' "$daemon_file" 2>/dev/null)
        fi

        echo -e " ${BLUE}当前加速器:${RESET}"
        [[ -n "$current_mirrors" ]] && echo -e "${GREEN}    $current_mirrors${RESET}" || echo -e "${WHITE}    未配置${RESET}"
        echo -e " ${BLUE}IPv6 状态 :${RESET} $(if [ "$ipv6_status" == "true" ]; then echo -e "${GREEN}已启用${RESET}"; else echo -e "${YELLOW}未启用${RESET}"; fi)"

        echo -e "${MAGENTA}----------------------------------------------------${RESET}"
        echo "  1. 添加全局镜像加速器 (内置多地域源)"
        echo "  2. 清空所有镜像加速器"
        echo "  3. 启用 Docker 内部 IPv6 支持"
        echo "  4. 禁用 Docker 内部 IPv6 支持"
        echo "  5. 重启 Docker 守护进程使修改生效"
        echo "  0. 返回上一级"
        echo -e "${MAGENTA}====================================================${RESET}"
        read -p "请选择操作 [0-5]: " conf_choice

        case "$conf_choice" in
            1)
                clear
                echo -e "${CYAN}=============== 添加 Docker 镜像加速源 ===============${RESET}"
                echo -e " ${YELLOW}提示: 海外机推荐 Google GCR 或官方直连，国内机建议使用自建或专属加速源${RESET}"
                echo -e "${MAGENTA}------------------------------------------------------${RESET}"
                echo "  1. [中国大陆] 腾讯云内网源 (仅限腾讯云机器使用)"
                echo "  2. [中国大陆] 道客云公共镜像源 (DaoCloud)"
                echo "  3. [美欧亚太] Google GCR 源 (推荐海外使用)"
                echo "  4. [全    球] Docker 官方直连源"
                echo "  5. [自 定 义] 手动输入加速源 URL (如阿里云专属加速地址)"
                echo "  0. 取消并返回上一级"
                echo -e "${MAGENTA}======================================================${RESET}"
                read -p "请选择加速源 [0-5]: " mirror_sel

                local mirror_url=""
                case "$mirror_sel" in
                    1) mirror_url="https://mirror.ccs.tencentyun.com" ;;
                    2) mirror_url="https://docker.m.daocloud.io" ;;
                    3) mirror_url="https://mirror.gcr.io" ;;
                    4) mirror_url="https://registry-1.docker.io" ;;
                    5)
                        read -p "请输入自定义加速器地址 (例: https://xxxx.mirror.aliyuncs.com): " custom_url
                        mirror_url=$(echo "$custom_url" | tr -d '[:space:]')
                        ;;
                    0) continue ;;
                    *) echo -e "${RED}无效选择${RESET}"; sleep 1; continue ;;
                esac

                if [[ "$mirror_url" =~ ^https?://[^[:space:]]+ ]]; then
                    mkdir -p /etc/docker
                    local temp_file
                    temp_file=$(mktemp)
                    if [ -s "$daemon_file" ]; then
                        if jq empty "$daemon_file" >/dev/null 2>&1; then
                            local existing_mirrors
                            existing_mirrors=$(jq -c '.["registry-mirrors"] // []' "$daemon_file")
                            jq --argjson mirrors "$(jq -c --argjson existing "$existing_mirrors" --arg url "$mirror_url" '$existing + [$url] | unique' <<< "{}")" '. + {"registry-mirrors": $mirrors}' "$daemon_file" > "$temp_file"
                        else
                            cp -a "$daemon_file" "${daemon_file}.broken_$(date +%s)"
                            echo -e "${YELLOW}检测到原 daemon.json 语法损坏，已自动备份并重建。${RESET}"
                            jq -n --arg url "$mirror_url" '{"registry-mirrors": [$url]}' > "$temp_file"
                        fi
                    else
                        jq -n --arg url "$mirror_url" '{"registry-mirrors": [$url]}' > "$temp_file"
                    fi
                    mv "$temp_file" "$daemon_file"
                    echo -e "${GREEN}加速源 [$mirror_url] 添加成功！${RESET}"
                    echo -e "${YELLOW}请记得执行选项 5 重启 Docker 服务以生效。${RESET}"
                else
                    echo -e "${RED}无效的 URL 地址 (必须以 http:// 或 https:// 开头)。${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            2)
                if [ -f "$daemon_file" ]; then
                    local temp_file
                    temp_file=$(mktemp)
                    jq 'del(.["registry-mirrors"])' "$daemon_file" > "$temp_file" 2>/dev/null || echo "{}" > "$temp_file"
                    if [ "$(tr -d '[:space:]' < "$temp_file")" == "{}" ]; then
                        rm -f "$daemon_file" "$temp_file"
                    else
                        mv "$temp_file" "$daemon_file"
                    fi
                    echo -e "${GREEN}加速器已清空！请执行选项 5 重启生效。${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            3)
                if [[ ! -d /proc/sys/net/ipv6 ]] || [[ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)" == "1" ]]; then
                    echo -e "${RED}拦截：当前宿主机系统已禁用 IPv6！此时启用 Docker IPv6 会导致 Docker 服务启动失败。${RESET}"
                    echo -e "${YELLOW}请先在主菜单 [1 -> 3] 恢复系统 IPv6 后再来开启。${RESET}"
                    echo "" && read -n 1 -s -r -p "按任意键返回..."
                    continue
                fi
                read -p "请输入 IPv6 子网 (默认 fd00:dead:beef::/48): " ipv6_subnet
                [[ -z "$ipv6_subnet" ]] && ipv6_subnet="fd00:dead:beef::/48"
                mkdir -p /etc/docker
                local temp_file
                temp_file=$(mktemp)
                if [ -s "$daemon_file" ] && jq empty "$daemon_file" >/dev/null 2>&1; then
                    jq --arg subnet "$ipv6_subnet" '. + {"ipv6": true, "fixed-cidr-v6": $subnet, "ip6tables": true}' "$daemon_file" > "$temp_file"
                else
                    [ -s "$daemon_file" ] && cp -a "$daemon_file" "${daemon_file}.broken_$(date +%s)"
                    jq -n --arg subnet "$ipv6_subnet" '{"ipv6": true, "fixed-cidr-v6": $subnet, "ip6tables": true}' > "$temp_file"
                fi
                mv "$temp_file" "$daemon_file"
                echo -e "${GREEN}Docker IPv6 (含 ip6tables NAT 支持) 已配置！请执行选项 5 重启生效。${RESET}"
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            4)
                if [ -f "$daemon_file" ]; then
                    local temp_file
                    temp_file=$(mktemp)
                    jq 'del(.ipv6) | del(.["fixed-cidr-v6"]) | del(.ip6tables)' "$daemon_file" > "$temp_file" 2>/dev/null || echo "{}" > "$temp_file"
                    if [ "$(tr -d '[:space:]' < "$temp_file")" == "{}" ]; then
                        rm -f "$daemon_file" "$temp_file"
                    else
                        mv "$temp_file" "$daemon_file"
                    fi
                    echo -e "${GREEN}IPv6 支持已移除！请执行选项 5 重启生效。${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            5)
                echo -e "${YELLOW}--> 正在重启 Docker 服务...${RESET}"
                systemctl restart docker && echo -e "${GREEN}重启成功，配置已生效！${RESET}" || echo -e "${RED}重启失败！请检查 /etc/docker/daemon.json 格式或 journalctl -u docker。${RESET}"
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            0) return ;;
        esac
    done
}

menu_docker_watchtower() {
    while true; do
        clear
        echo -e "${CYAN}=============== Watchtower 自动更新管理 ===============${RESET}"
        if ! command -v docker &>/dev/null; then echo -e "${RED}未检测到 Docker，请先安装！${RESET}"; sleep 2; return; fi

        local watchtower_id wt_status
        watchtower_id=$(docker ps -a --filter "name=^/watchtower$" --format "{{.ID}}")
        if [ -n "$watchtower_id" ]; then
            wt_status=$(docker ps -a --filter "name=^/watchtower$" --format "{{.Status}}")
            echo -e " ${BLUE}运行状态:${RESET} ${GREEN}已部署 ($wt_status)${RESET}"
        else
            echo -e " ${BLUE}运行状态:${RESET} ${YELLOW}未部署${RESET}"
        fi

        echo -e "${MAGENTA}-------------------------------------------------------${RESET}"
        echo "  1. 部署/重置自动更新 (默认每天凌晨2点巡检并清理旧镜像)"
        echo "  2. 删除 Watchtower 停止自动更新"
        echo "  3. 立即查看 Watchtower 运行日志"
        echo "  0. 返回上一级"
        echo -e "${MAGENTA}=======================================================${RESET}"
        read -p "请选择操作 [0-3]: " wt_choice

        case "$wt_choice" in
            1)
                [[ -n "$watchtower_id" ]] && docker rm -f "$watchtower_id" >/dev/null
                local wt_img="nickfedor/watchtower:latest"
                local pull_ok=0
                echo -e "${YELLOW}--> 正在拉取最新版 Watchtower 镜像 (兼容新版 Docker API)...${RESET}"
                if docker pull "$wt_img" >/dev/null 2>&1; then
                    pull_ok=1
                else
                    wt_img="containrrr/watchtower:latest"
                    docker pull "$wt_img" >/dev/null 2>&1 && pull_ok=1
                fi

                if [[ "$pull_ok" -ne 1 ]]; then
                    echo -e "${RED}拉取 Watchtower 镜像失败，请检查服务器网络或镜像加速器配置！${RESET}"
                    echo "" && read -n 1 -s -r -p "按任意键返回..."
                    continue
                fi

                local DOCKER_API
                DOCKER_API=$(docker version --format '{{.Server.APIVersion}}' 2>/dev/null)
                [[ -z "$DOCKER_API" ]] && DOCKER_API="1.44"
                echo -e "${YELLOW}--> 正在启动 Watchtower 容器 (宿主机 API: $DOCKER_API)...${RESET}"
                if docker run -d --name watchtower --restart unless-stopped \
                    -e DOCKER_API_VERSION="$DOCKER_API" \
                    -e TZ="Asia/Hong_Kong" \
                    -v /var/run/docker.sock:/var/run/docker.sock \
                    "$wt_img" --schedule "0 0 2 * * *" --cleanup; then
                    echo -e "${GREEN}✅ Watchtower 自动更新服务已启动，每天凌晨 2 点 (HKT) 自动更新并清理！${RESET}"
                else
                    echo -e "${RED}部署失败！${RESET}"
                fi
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            2)
                [[ -n "$watchtower_id" ]] && docker rm -f "$watchtower_id" >/dev/null
                echo -e "${GREEN}Watchtower 自动更新守护已停止并删除！${RESET}"
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            3)
                [[ -n "$watchtower_id" ]] && docker logs --tail 100 watchtower || echo -e "${RED}Watchtower 未部署。${RESET}"
                echo "" && read -n 1 -s -r -p "按任意键返回..." ;;
            0) return ;;
        esac
    done
}

menu_docker_main() {
    while true; do
        clear
        echo -e "${CYAN}==================== [7] Docker 综合管理 ====================${RESET}"
        if command -v docker &>/dev/null; then
            local dk_ver
            dk_ver=$(docker -v | awk '{print $3}' | tr -d ',')
            echo -e " ${BLUE}Docker 状态:${RESET} ${GREEN}正常运行 (v$dk_ver)${RESET}"
        else
            echo -e " ${BLUE}Docker 状态:${RESET} ${RED}未安装${RESET}"
        fi
        echo -e "${MAGENTA}-------------------------------------------------------------${RESET}"
        echo "  1. 引擎管理: Docker 部署 / 强行升级 / 彻底卸载"
        echo "  2. 容器管家: 启动 / 停止 / 查看日志 / 平滑更新镜像"
        echo "  3. 镜像清理: 查看镜像 / 删除特定镜像 / 系统空间释放"
        echo "  4. 网络进阶: 全局镜像加速器 (Mirror) / IPv6 赋能"
        echo "  5. 自动维护: Watchtower 自动更新巡检配置"
        echo "  0. 返回主菜单"
        echo -e "${MAGENTA}=============================================================${RESET}"
        read -p "请选择操作 [0-5]: " d_main_choice

        case "$d_main_choice" in
            1) install_docker ;;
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
# 主菜单 (硬件探针与全能看板)
# ==========================================
main_menu() {
    while true; do
        RAM_TOTAL=$(LC_ALL=C free -m | awk '/Mem:/ {printf "%.1f GB", $2/1024}')
        RAM_USED=$(LC_ALL=C free -m | awk '/Mem:/ {printf "%.1f GB", $3/1024}')
        SWAP_TOTAL=$(LC_ALL=C free -m | awk '/Swap:/ {printf "%.1f GB", $2/1024}')
        RAM_INFO="${RAM_USED} / ${RAM_TOTAL} (Swap: ${SWAP_TOTAL})"

        DISK_TOTAL=$(df -Ph / | awk 'NR==2 {print $2}')
        DISK_USED=$(df -Ph / | awk 'NR==2 {print $3}')
        DISK_PCT=$(df -Ph / | awk 'NR==2 {print $5}')
        DISK_INFO="${DISK_USED} / ${DISK_TOTAL} (${DISK_PCT})"

        clear
        echo -e "${MAGENTA}=========================================================${RESET}"
        echo -e "${CYAN}             VPS 综合环境配置管理工具 6.2                     ${RESET}"
        echo -e "${MAGENTA}=========================================================${RESET}"
        echo -e " ${BLUE}系统环境 :${RESET} ${WHITE}${SYS_PRETTY_NAME}${RESET}"
        echo -e " ${BLUE}当前内核 :${RESET} ${WHITE}${KERNEL_DISPLAY}${RESET}"
        echo -e " ${BLUE}CPU 信息 :${RESET} ${WHITE}${CPU_INFO}${RESET}"
        echo -e " ${BLUE}内存状态 :${RESET} ${WHITE}${RAM_INFO}${RESET}"
        echo -e " ${BLUE}硬盘占用 :${RESET} ${WHITE}${DISK_INFO}${RESET}"
        echo -e "${MAGENTA}---------------------------------------------------------${RESET}"
        echo -e " ${BLUE}内网 IPv4:${RESET} ${WHITE}${LOCAL_IP_STR}${RESET}"
        echo -e " ${BLUE}公网 IPv4:${RESET} ${GREEN}${PUBLIC_IPV4}${RESET}"
        echo -e " ${BLUE}公网 IPv6:${RESET} ${GREEN}${PUBLIC_IPV6}${RESET}"
        echo -e " ${BLUE}网络 ASN :${RESET} ${WHITE}${IP_ASN}${RESET}"
        echo -e " ${BLUE}地理位置 :${RESET} ${WHITE}${IP_LOC}${RESET}"
        echo -e "${MAGENTA}---------------------------------------------------------${RESET}"
        echo -e "  ${YELLOW}1.${RESET} 系统基础设置 (主机名 / Swap / IPv6)"
        echo -e "  ${YELLOW}2.${RESET} 节点创建与反代 (Shoes / Caddy)"
        echo -e "  ${YELLOW}3.${RESET} 实用工具箱 (测速 / DDNS / 网络探针)"
        echo -e "  ${YELLOW}4.${RESET} 综合安全防御配置 (UFW / F2B / SSH)"
        echo -e "  ${YELLOW}5.${RESET} 内核安装与清理 (防篡改)"
        echo -e "  ${YELLOW}6.${RESET} 综合测试脚本合集 (NQ / 解锁 / SSD / IP质量)"
        echo -e "  ${YELLOW}7.${RESET} Docker 综合管理"
        echo -e "  ${RED}9.${RESET} 重启服务器 (Reboot)"
        echo -e "  ${WHITE}0.${RESET} 退出脚本"
        echo -e "${MAGENTA}=========================================================${RESET}"

        read -p "  请输入选项: " choice
        case "$choice" in
            1) menu_system_base ;;
            2) menu_services ;;
            3) manage_tools ;;
            4) menu_security ;;
            5) manage_kernel ;;
            6) run_network_tests ;;
            7) menu_docker_main ;;
            9) echo -e "${RED}正在重启...${RESET}"; reboot ;;
            0) exit 0 ;;
            *) sleep 1 ;;
        esac
    done
}

# ==========================================
# 启动顺序
# ==========================================
auto_init
check_kernel_cleanup
load_system_info
main_menu
