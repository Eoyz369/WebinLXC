#!/bin/sh
# ↑ 故意用 /bin/sh 而不是 /usr/bin/env bash：
#   「env」在核到 CRLF 时会去找一个名叫 "bash\r" 的程序，直接失败且
#   没有任何补救机会（那时脚本代码一行都还没执行）。而内核本身解析
#   `#!` 时是**忽略行尾 \r** 的，所以写死 /bin/sh 反而更耐操。
#   下面是 sh 兼容的引导段：确认有 bash 后立刻把控制权交回 bash，
#   并顺手把 CRLF 修掉，之后全部逻辑仍由 bash 执行。
# ============================================================
# web.sh V0.1 - 独立 nginx 管理脚本（安装 / 启停 / 站点 / 反向代理 / 远程部署 / 端口管理）
#
# 完全独立运行，不依赖任何其它脚本，也不改动其它脚本的配置。
# 支持 Debian / Ubuntu / CentOS / Rocky / Alma / Fedora / Alpine / Arch / openSUSE，
# systemd / OpenRC / sysvinit / 无 init 环境都能跑。
# 特别适配 LXC 容器：容器内「有 systemctl 但 PID 1 不是 systemd」时自动改用
# sysvinit（/etc/init.d）或直接进程方式，不会卡死在 systemctl 报错上。
# 静态站点支持 SPA 回退（try_files $uri $uri/ /index.html），
# 支持从 URL 远程下载 zip / tar 包并解压部署到站点目录。
# 每个站点独立监听端口，创建/编辑/改端口时自动检查端口冲突与占用。
# ============================================================

# ---------- sh 引导段（必须保持 POSIX 兼容，不能用 bash 语法） ----------
# 目标：把 CRLF 修掉，再用 bash 重新执行自己。
# 判定方式：不看 $0、不比对路径（$0 在 `sh -c` / 管道场景下不可靠），
#   直接看当前解释器是不是 bash —— 只要不是，就无条件换成 bash 再跑一次。
if [ -z "${BASH_VERSION:-}" ]; then
    _web_bash=""
    for _c in /bin/bash /usr/bin/bash /usr/local/bin/bash /opt/homebrew/bin/bash /bin/sh; do
        [ -x "$_c" ] && { _web_bash="$_c"; break; }
    done
    case "$_web_bash" in
        *bash) : ;;
        *) echo "错误：未找到 bash，本脚本需要 bash 运行（请先安装：apt install bash / apk add bash）" >&2; exit 1 ;;
    esac
    # 修 CRLF：只要检测到 \r 就转一份干净的再用 bash 跑
    # 检测用 tr 而不是 `grep -qU`：-U 是 GNU grep 专有选项，BusyBox 不认。
    _web_self="$0"
    if [ -r "$_web_self" ] && [ "$(tr -cd '\r' < "$_web_self" 2>/dev/null | wc -c)" -gt 0 ] 2>/dev/null; then
        if tr -d '\r' < "$_web_self" > "${_web_self}.lf.tmp" 2>/dev/null; then
            cat "${_web_self}.lf.tmp" > "$_web_self" 2>/dev/null || true
            chmod 0755 "$_web_self" 2>/dev/null || true
            rm -f "${_web_self}.lf.tmp" 2>/dev/null
            printf '\033[33m⚠ 检测到 CRLF 行尾，已自动转换为 LF\033[0m\n'
        fi
    fi
    _web_target="$_web_self"
    case "$_web_target" in
        /*) : ;;
        */*) _web_target="$(cd "$(dirname "$_web_target")" 2>/dev/null && pwd)/$(basename "$_web_target")" ;;
        *)   _web_target="$(pwd)/$_web_target" ;;
    esac
    if [ ! -r "$_web_target" ]; then
        echo "错误：无法重新以 bash 运行本脚本（\$0=$_web_self）。" >&2
        echo "请改用：bash ./web.sh  执行。" >&2
        exit 1
    fi
    exec "$_web_bash" "$_web_target" "$@" || {
        echo "错误：无法切换到 bash 执行（exec $_web_bash 失败）。" >&2
        echo "请手动执行：$_web_bash \"$_web_target\"" >&2
        exit 1
    }
fi
if [ -z "${BASH_VERSION:-}" ]; then
    echo "错误：本脚本需要 bash 运行，当前解释器不支持。" >&2
    exit 1
fi
# ============================================================
# 以下为 bash 实现
# ============================================================

set -u
# 刻意不使用 `set -e`：脚本大量依赖 `cmd || fallback` 的探测式写法，
# 失败属于正常分支；改为显式 warn/return 处理。
if [ -n "${BASH_VERSION:-}" ]; then
    set -o pipefail
fi
export LANG=C.UTF-8 LC_ALL=C.UTF-8

VERSION="V0.1"

# ---------- 更新地址 ----------
# 改成你的 GitHub 仓库 raw 地址；留占位时「检测更新」会提示未配置。
UPDATE_URL="https://raw.githubusercontent.com/USER/REPO/main/web.sh"

# ---------- 路径常量 ----------
WEB_ETC="/etc/web.sh"                          # web.sh 自己的数据目录
SITE_META_DIR="${WEB_ETC}/sites"               # 站点记录（<name>.meta）
SITE_DISABLED_DIR="${WEB_ETC}/disabled"        # 停用站点的 conf 暂存
NGINX_MAIN_CONF="/etc/nginx/nginx.conf"
NGINX_INSTALL_LOG="/tmp/web-sh-nginx-install.log"
NGINX_UNINSTALL_LOG="/tmp/web-sh-nginx-uninstall.log"
SITE_CONF_PREFIX="web-"                        # 站点配置文件名前缀：web-<name>.conf

# ---------- 全局状态（set -u 下先声明） ----------
OS="unknown"; VER=""; INIT="none"
RC_SERVICE=""; RC_UPDATE=""
IS_CONTAINER=0
NGINX_BIN=""
VHOST_DIR=""
S_NAME=""; S_TYPE=""; S_DOMAIN=""; S_PORT=""; S_ROOT=""; S_UPSTREAM=""; S_WS="0"; S_SPA="0"; S_CREATED=""
SITE_TOTAL=0; SITE_ENABLED=0; SITE_DISABLED=0
_MENU_INPUT=""; _ASK_VALUE=""; _PICKED_SITE=""; _DW=0

RED=$'\033[31m'; GREEN=$'\033[32m'; YELLOW=$'\033[33m'
CYAN=$'\033[36m'; BLUE=$'\033[34m'; BOLD=$'\033[1m'; RESET=$'\033[0m'
DIM=$'\033[2m'; MAGENTA=$'\033[35m'; INVERT=$'\033[7m'

die(){ echo "${RED}错误：$*${RESET}"; exit 1; }
ok(){ echo "${GREEN}✓ $*${RESET}"; }
warn(){ echo "${YELLOW}⚠ $*${RESET}"; }
info(){ echo "${CYAN}→ $*${RESET}"; }

# 暂停：只在交互终端里等回车；非交互直接返回，不卡住。
pause(){
    if [ -t 0 ]; then
        read -r -p "按 Enter 返回..." _ || true
    elif [ -r /dev/tty ] && [ -w /dev/tty ]; then
        read -r -p "按 Enter 返回..." _ </dev/tty || true
    fi
}

# 清屏：非交互终端或 TERM 未设置时静默跳过，避免 "TERM environment variable not set" 刷屏。
_clear(){
    if [ -t 1 ] && [ -n "${TERM:-}" ] && command -v clear >/dev/null 2>&1; then
        clear 2>/dev/null || true
    fi
}

# ---------- 交互输入统一入口 ----------
# 菜单循环统一用：`_menu_read "请选择： " || return`，结果在 _MENU_INPUT。
#   1) EOF / 无输入返回 1，调用方直接 return，不会死循环
#   2) 空行静默重问
#   3) 去掉首尾空白
_menu_read(){
    local _prompt="${1:-请选择： }"
    while :; do
        _MENU_INPUT=""
        IFS= read -r -p "$_prompt" _MENU_INPUT || return 1
        _MENU_INPUT="${_MENU_INPUT#"${_MENU_INPUT%%[![:space:]]*}"}"
        _MENU_INPUT="${_MENU_INPUT%"${_MENU_INPUT##*[![:space:]]}"}"
        [ -n "$_MENU_INPUT" ] && return 0
    done
}

# 普通字段输入：优先当前终端，其次 /dev/tty；EOF 返回 1。
_ask(){
    local _prompt="$1"
    _ASK_VALUE=""
    if [ -t 0 ]; then
        IFS= read -r -p "$_prompt" _ASK_VALUE || return 1
    elif [ -r /dev/tty ] && [ -w /dev/tty ]; then
        printf '%s' "$_prompt" >/dev/tty 2>/dev/null || true
        IFS= read -r _ASK_VALUE </dev/tty 2>/dev/null || return 1
    else
        return 1
    fi
    return 0
}

# 无效输入统一反馈：一句短提示 + 短暂停顿。
_bad_choice(){
    local hint="${1:-请输入菜单中的编号}"
    warn "无效选项 — ${hint}"
    sleep 0.5 2>/dev/null || sleep 1
}

trim(){
    local s="${1:-}"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

# ---------- UI helpers ----------
panel(){
    local text="$1" show_ver="${2:-ver}"
    local tw=0 i ch
    for ((i=0; i<${#text}; i++)); do
        ch="${text:i:1}"
        case "$ch" in
            [!\ -~]) tw=$((tw+2)) ;;
            *)       tw=$((tw+1)) ;;
        esac
    done
    local tag="" tagw=0
    if [ "$show_ver" = "ver" ] && [ -n "$VERSION" ]; then
        tag="web.sh $VERSION"
        for ((i=0; i<${#tag}; i++)); do
            ch="${tag:i:1}"
            case "$ch" in
                [!\ -~]) tagw=$((tagw+2)) ;;
                *)       tagw=$((tagw+1)) ;;
            esac
        done
        [ $(( 2 + tw + tagw + 2 )) -gt 50 ] && { tag=""; tagw=0; }
    fi
    local fill=$(( 50 - 2 - tw - tagw - 2 ))
    [ "$fill" -lt 0 ] && fill=0
    if [ -n "$tag" ]; then
        printf '\n%s  %s%*s%s  %s\n%s\n' \
            "$INVERT$BOLD" "$text" "$fill" "" "$tag" "$RESET" "$RESET"
    else
        printf '\n%s  %s%*s%s\n%s\n' \
            "$INVERT$BOLD" "$text" "$fill" "" "$RESET" "$RESET"
    fi
}
hr(){ printf '%s%s%s\n' "$DIM" "──────────────────────────────────────────────────" "$RESET"; }

# 计算终端显示宽度：ASCII 1 格，中文/全角 2 格；结果写进全局 _DW（零 fork）。
dwcalc(){
    local t="$1" w=0 i ch
    for ((i=0; i<${#t}; i++)); do
        ch="${t:i:1}"
        case "$ch" in
            [!\ -~]) w=$((w+2)) ;;
            *)       w=$((w+1)) ;;
        esac
    done
    _DW=$w
}

# 键值行：标签按显示宽度补空格到 10 列。
kv(){
    local k="$1" v="$2" color="${3:-$RESET}"
    local w pad
    dwcalc "$k"; w=$_DW
    pad=$((10-w)); [ "$pad" -lt 0 ] && pad=0
    printf '  %s%s%s%*s %s%s%s\n' "$DIM" "$k" "$RESET" "$pad" "" "$color" "$v" "$RESET"
}

# 菜单项：编号弱化、标题加粗、说明灰字按显示宽度对齐 12 列。
mi(){
    local no="$1" title="$2" desc="${3:-}" color="${4:-}"
    printf '  %s%2s%s  ' "$DIM" "$no" "$RESET"
    if [ -n "$color" ]; then
        printf '%s%s%s%s' "$BOLD" "$color" "$title" "$RESET"
    else
        printf '%s%s%s' "$BOLD" "$title" "$RESET"
    fi
    if [ -n "$desc" ]; then
        local w pad
        dwcalc "$title"; w=$_DW
        pad=$((14 - w)); [ "$pad" -lt 2 ] && pad=2
        printf '%*s%s%s%s' "$pad" "" "$DIM" "$desc" "$RESET"
    fi
    printf '\n'
}
mi_back(){ printf '  %s%2s  %s%s\n' "$DIM" "0" "返回（q）" "$RESET"; }
section(){ printf '  %s── %s ──%s\n' "$DIM" "$1" "$RESET"; }

# 按显示宽度左对齐（用于列表表格）。
_pad(){
    local s="$1" width="$2" w n
    dwcalc "$s"; w=$_DW
    n=$((width - w)); [ "$n" -lt 0 ] && n=0
    printf '%s%*s' "$s" "$n" ""
}

status_dot(){
    if [ "$1" = "1" ]; then printf '%s●%s' "$GREEN" "$RESET"
    else printf '%s●%s' "$RED" "$RESET"; fi
}

# ---------- 系统 / 服务管理器探测 ----------
detect_os(){
    OS="unknown"; VER=""
    # 子 shell 里 source，避免 os-release 的 VERSION 覆盖本脚本的 VERSION
    if [ -r /etc/os-release ]; then
        OS="$(  . /etc/os-release 2>/dev/null; printf '%s' "${ID:-unknown}" )"
        VER="$( . /etc/os-release 2>/dev/null; printf '%s' "${VERSION_ID:-}" )"
    fi
    OS="${OS:-unknown}"
    case "$OS" in
        debian|ubuntu|armbian|raspbian|centos|rhel|rocky|almalinux|fedora|amazon|ol|alpine|arch|manjaro|opensuse*|suse|sles) ;;
        *) warn "未验证系统：$OS；脚本仍会尝试运行" ;;
    esac
    detect_init
    detect_container
}

# 只探测 init 管理器（安装 nginx 后可重复调用）。
# 关键：systemd 必须真的是启动管理器（/run/systemd/system 存在，即 PID 1 为 systemd），
# 不能只看 systemctl 二进制是否存在 —— LXC / Docker 精简容器里常见「有 systemctl、
# 但 PID 1 是 sysvinit 或直接进程」，此时所有 systemctl 命令都会报
# "Failed to connect to bus"，必须回落到 sysvinit 或直接进程管理。
detect_init(){
    INIT="none"; RC_SERVICE=""; RC_UPDATE=""
    if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
        INIT="systemd"
        return 0
    fi
    # 不能只靠 command -v rc-service：精简系统 PATH 常缺 /sbin
    if command -v rc-service >/dev/null 2>&1; then
        INIT="openrc"; RC_SERVICE="$(command -v rc-service)"
    elif [ -x /sbin/rc-service ]; then
        INIT="openrc"; RC_SERVICE="/sbin/rc-service"
    elif [ -x /usr/sbin/rc-service ]; then
        INIT="openrc"; RC_SERVICE="/usr/sbin/rc-service"
    elif [ -x /etc/init.d/nginx ] || command -v service >/dev/null 2>&1; then
        INIT="sysv"
    fi
    if [ "$INIT" = "openrc" ]; then
        if command -v rc-update >/dev/null 2>&1; then RC_UPDATE="$(command -v rc-update)"
        elif [ -x /sbin/rc-update ]; then RC_UPDATE="/sbin/rc-update"
        elif [ -x /usr/sbin/rc-update ]; then RC_UPDATE="/usr/sbin/rc-update"
        else RC_UPDATE="rc-update"; fi
    fi
    return 0
}

# 容器探测（LXC / Docker / Podman / systemd-nspawn 等），只用于状态展示与提示。
detect_container(){
    IS_CONTAINER=0
    if [ -f /run/systemd/container ] || [ -f /.dockerenv ] || [ -f /run/.containerenv ]; then
        IS_CONTAINER=1; return 0
    fi
    if [ -r /proc/1/environ ] && tr '\0' '\n' < /proc/1/environ 2>/dev/null | grep -q '^container='; then
        IS_CONTAINER=1; return 0
    fi
    if [ -r /proc/1/cgroup ] && grep -qE '(lxc|docker|podman|kubepods|machine)' /proc/1/cgroup 2>/dev/null; then
        IS_CONTAINER=1; return 0
    fi
    if command -v systemd-detect-virt >/dev/null 2>&1; then
        case "$(systemd-detect-virt -c 2>/dev/null)" in
            lxc|docker|podman|systemd-nspawn|container-other) IS_CONTAINER=1 ;;
        esac
    fi
    return 0
}

# 服务管理器可读名称
_init_label(){
    case "$INIT" in
        systemd) printf 'systemd' ;;
        openrc)  printf 'OpenRC' ;;
        sysv)    printf 'sysvinit（/etc/init.d）' ;;
        *)       printf '直接进程（无 init）' ;;
    esac
}

need_root(){
    [ "$(id -u 2>/dev/null || echo 1)" = "0" ] || die "需要 root 权限，请用 root 运行（例如：sudo bash web.sh）"
}

# ---------- nginx 基础探测 ----------
nginx_bin_path(){
    local p
    p="$(command -v nginx 2>/dev/null)"
    if [ -n "$p" ] && [ -x "$p" ]; then printf '%s' "$p"; return 0; fi
    for p in /usr/sbin/nginx /usr/local/sbin/nginx /usr/local/nginx/sbin/nginx /sbin/nginx; do
        [ -x "$p" ] && { printf '%s' "$p"; return 0; }
    done
    return 1
}
refresh_nginx_bin(){
    NGINX_BIN="$(nginx_bin_path 2>/dev/null || true)"
}
nginx_available(){
    [ -n "${NGINX_BIN:-}" ] && [ -x "$NGINX_BIN" ]
}
nginx_version(){
    nginx_available || { printf ''; return 1; }
    "$NGINX_BIN" -v 2>&1 | sed -n 's/^nginx version: //p' | head -n1
}

# 读 /etc/nginx/nginx.conf，找出位于 http { } 内部的 include 目录。
# 只有 http 上下文里 server / map 才合法，所以必须以它为准。
_nginx_http_include_dir(){
    local conf="$NGINX_MAIN_CONF"
    [ -r "$conf" ] || return 0
    awk '
        /^[ \t]*#/ { next }
        {
            line = $0
            sub(/#.*/, "", line)
            n = gsub(/\{/, "{", line)
            m = gsub(/\}/, "}", line)
            if (depth >= 1 && line ~ /include[ \t]+[^;]*\*[^;]*;/) {
                s = line
                sub(/^.*include[ \t]+/, "", s)
                sub(/[ \t]*;.*$/, "", s)
                sub(/\/\*.*$/, "", s)
                gsub(/[ \t]+$/, "", s)
                print s
                exit
            }
            depth += n - m
        }
    ' "$conf" 2>/dev/null
}

detect_nginx_dir(){
    local d=""
    if nginx_available || [ -r "$NGINX_MAIN_CONF" ]; then
        d="$(_nginx_http_include_dir)"
    fi
    case "$d" in
        "") ;;
        /*) ;;
        *) d="/etc/nginx/$d" ;;
    esac
    if [ -z "$d" ] || [ ! -d "$d" ]; then
        d=""
        for _c in /etc/nginx/http.d /etc/nginx/conf.d /etc/nginx/sites-enabled /etc/nginx/vhosts.d; do
            [ -d "$_c" ] && { d="$_c"; break; }
        done
    fi
    if [ -z "$d" ]; then
        case "$OS" in
            alpine) d="/etc/nginx/http.d" ;;
            *)      d="/etc/nginx/conf.d" ;;
        esac
    fi
    VHOST_DIR="${d%/}"
}

# 站点配置候选目录（探测失手时依次重试）
_nginx_conf_candidates(){
    printf '%s\n' \
        "${VHOST_DIR:-}" \
        /etc/nginx/http.d \
        /etc/nginx/conf.d \
        /etc/nginx/sites-enabled \
        /etc/nginx/vhosts.d
}

# 写入后的自检 + 自动纠位：只认「nginx -t 报错文本里出现本文件名」。
# 各发行版 conf.d 上下文不同（Alpine 的 conf.d 在主上下文，放 server 非法），
# 写错位置会让整台 nginx 校验失败，所以再加一道实测兜底。
_web_place_verify(){
    local cur="$1" out d target tmp base
    nginx_available || return 0
    out="$("$NGINX_BIN" -t 2>&1)"
    base="${cur##*/}"
    printf '%s\n' "$out" | grep -qF "$base" || return 0
    tmp="${cur}.bak.$$"
    cp -f "$cur" "$tmp" 2>/dev/null || return 0
    for d in $(_nginx_conf_candidates); do
        [ -n "$d" ] || continue
        [ "$d" = "${cur%/*}" ] && continue
        target="${d%/}/$base"
        mkdir -p "$d" 2>/dev/null || continue
        cp -f "$tmp" "$target" 2>/dev/null || continue
        rm -f "$cur" 2>/dev/null || true
        out="$("$NGINX_BIN" -t 2>&1)"
        if ! printf '%s\n' "$out" | grep -qF "$base"; then
            rm -f "$tmp" 2>/dev/null || true
            VHOST_DIR="${d%/}"
            ok "站点配置改放到 ${target}（原目录的 nginx 上下文不允许 server）"
            return 0
        fi
        rm -f "$target" 2>/dev/null || true
        cp -f "$tmp" "$cur" 2>/dev/null || true
    done
    rm -f "$tmp" 2>/dev/null || true
    rm -f "$cur" 2>/dev/null || true
    warn "nginx 各候选目录都放不下站点配置，已删除 ${cur} 以免拖垮 nginx"
    info "请确认 vhost 目录：grep -n 'include' /etc/nginx/nginx.conf"
    return 1
}

# ---------- nginx 安装 / 卸载 / 服务控制 ----------
_nginx_timeout_cmd(){
    if command -v timeout >/dev/null 2>&1; then printf 'timeout 600'; fi
}

nginx_install(){
    local log="$NGINX_INSTALL_LOG" rc=0 T=""
    T="$(_nginx_timeout_cmd)"
    : > "$log" 2>/dev/null || true
    case "$OS" in
        debian|ubuntu|armbian|raspbian)
            DEBIAN_FRONTEND=noninteractive $T apt-get update -y >>"$log" 2>&1 || true
            DEBIAN_FRONTEND=noninteractive $T apt-get install -y nginx >>"$log" 2>&1 || rc=$? ;;
        centos|rhel|rocky|almalinux|fedora|amazon|ol)
            if command -v dnf >/dev/null 2>&1; then
                $T dnf install -y nginx >>"$log" 2>&1 || rc=$?
            elif command -v yum >/dev/null 2>&1; then
                $T yum install -y epel-release >>"$log" 2>&1 || true
                $T yum install -y nginx >>"$log" 2>&1 || rc=$?
            else
                return 1
            fi ;;
        alpine)
            $T apk add nginx >>"$log" 2>&1 || rc=$? ;;
        arch|manjaro)
            $T pacman -Sy --noconfirm --needed nginx >>"$log" 2>&1 || rc=$? ;;
        opensuse*|suse|sles)
            $T zypper --non-interactive install -y nginx >>"$log" 2>&1 || rc=$? ;;
        *)
            return 1 ;;
    esac
    hash -r 2>/dev/null || true
    refresh_nginx_bin
    detect_init
    if ! nginx_available; then
        warn "nginx 安装失败（退出码 ${rc}），包管理器日志（末 15 行）："
        tail -n 15 "$log" 2>/dev/null | sed 's/^/    /'
        return 1
    fi
    return 0
}

nginx_uninstall(){
    local log="$NGINX_UNINSTALL_LOG" rc=0 T=""
    T="$(_nginx_timeout_cmd)"
    : > "$log" 2>/dev/null || true
    case "$OS" in
        debian|ubuntu|armbian|raspbian)
            # 只用一趟 autoremove：nginx 是元包，会顺带收掉 nginx-core / nginx-common；
            # 两轮 apt 事务在内存紧张的小鸡上容易被 OOM Killer 干掉。
            DEBIAN_FRONTEND=noninteractive $T apt-get autoremove -y nginx >>"$log" 2>&1 || rc=$? ;;
        centos|rhel|rocky|almalinux|fedora|amazon|ol)
            if command -v dnf >/dev/null 2>&1; then
                $T dnf remove -y nginx >>"$log" 2>&1 || rc=$?
            elif command -v yum >/dev/null 2>&1; then
                $T yum remove -y nginx >>"$log" 2>&1 || rc=$?
            else
                return 1
            fi ;;
        alpine)
            $T apk del nginx >>"$log" 2>&1 || rc=$? ;;
        arch|manjaro)
            $T pacman -R --noconfirm nginx >>"$log" 2>&1 || rc=$? ;;
        opensuse*|suse|sles)
            $T zypper --non-interactive remove -y nginx >>"$log" 2>&1 || rc=$? ;;
        *)
            return 1 ;;
    esac
    hash -r 2>/dev/null || true
    refresh_nginx_bin
    detect_init
    if nginx_available; then
        warn "nginx 卸载失败（退出码 ${rc}），包管理器日志（末 15 行）："
        tail -n 15 "$log" 2>/dev/null | sed 's/^/    /'
        return 1
    fi
    return 0
}

nginx_running(){
    if [ "$INIT" = "systemd" ] && command -v systemctl >/dev/null 2>&1; then
        systemctl is-active --quiet nginx 2>/dev/null && return 0 || return 1
    fi
    if [ "$INIT" = "openrc" ] && [ -n "$RC_SERVICE" ]; then
        "$RC_SERVICE" nginx status >/dev/null 2>&1 && return 0 || return 1
    fi
    local f pid=""
    for f in /run/nginx.pid /var/run/nginx.pid; do
        if [ -s "$f" ]; then
            pid="$(cat "$f" 2>/dev/null)"
            [ -n "$pid" ] && break
        fi
    done
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then return 0; fi
    if command -v pgrep >/dev/null 2>&1; then
        pgrep -f 'nginx: master process' >/dev/null 2>&1 && return 0
    fi
    return 1
}

nginx_pid(){
    local pid="" f
    if [ "$INIT" = "systemd" ] && command -v systemctl >/dev/null 2>&1; then
        pid="$(systemctl show -p MainPID --value nginx 2>/dev/null)"
        [ "$pid" = "0" ] && pid=""
        if [ -z "$pid" ]; then
            pid="$(systemctl show -p MainPID nginx 2>/dev/null | sed -n 's/^MainPID=//p' | head -n1)"
            [ "$pid" = "0" ] && pid=""
        fi
    fi
    if [ -z "$pid" ]; then
        for f in /run/nginx.pid /var/run/nginx.pid; do
            if [ -s "$f" ]; then
                pid="$(cat "$f" 2>/dev/null)"
                [ -n "$pid" ] && break
            fi
        done
    fi
    if [ -z "$pid" ] && command -v pgrep >/dev/null 2>&1; then
        pid="$(pgrep -f 'nginx: master process' 2>/dev/null | head -n1)"
    fi
    printf '%s' "$pid"
}

# 校验并（重新）加载 nginx；跨 init 适配。返回 0 = 成功。
nginx_reload(){
    nginx_available || { warn "本机没有 nginx"; return 1; }
    local _tout
    if ! _tout="$("$NGINX_BIN" -t 2>&1)"; then
        warn "nginx 配置校验失败（nginx -t），未应用更改："
        printf '%s\n' "$_tout" | sed 's/^/    /'
        return 1
    fi
    case "$INIT" in
        systemd)
            if systemctl is-active --quiet nginx 2>/dev/null; then
                systemctl reload nginx >/dev/null 2>&1 && return 0
                systemctl restart nginx >/dev/null 2>&1 && return 0
            else
                systemctl enable nginx >/dev/null 2>&1
                systemctl start nginx >/dev/null 2>&1 && return 0
            fi ;;
        openrc)
            if "$RC_SERVICE" nginx status >/dev/null 2>&1; then
                "$RC_SERVICE" nginx reload >/dev/null 2>&1 && return 0
                "$RC_SERVICE" nginx restart >/dev/null 2>&1 && return 0
            else
                "$RC_UPDATE" add nginx default >/dev/null 2>&1
                "$RC_SERVICE" nginx start >/dev/null 2>&1 && return 0
            fi ;;
        sysv)
            # LXC / 精简容器常见：有 /etc/init.d/nginx 但没有 systemd
            if [ -x /etc/init.d/nginx ]; then
                /etc/init.d/nginx reload >/dev/null 2>&1 && return 0
                /etc/init.d/nginx restart >/dev/null 2>&1 && return 0
            fi ;;
    esac
    # 兜底（无 init）：pid 文件缺失时 `nginx -s reload` 必然报 invalid PID
    if [ -s /run/nginx.pid ] || [ -s /var/run/nginx.pid ]; then
        "$NGINX_BIN" -s reload >/dev/null 2>&1 && return 0
    fi
    "$NGINX_BIN" >/dev/null 2>&1 && return 0
    return 1
}

nginx_test(){
    if ! nginx_available; then warn "本机没有 nginx"; return 1; fi
    local out
    if out="$("$NGINX_BIN" -t 2>&1)"; then
        ok "nginx 配置校验通过"
        printf '%s\n' "$out" | sed 's/^/    /'
        return 0
    else
        warn "nginx 配置校验失败："
        printf '%s\n' "$out" | sed 's/^/    /'
        return 1
    fi
}

svc_start(){
    nginx_available || { warn "本机没有 nginx"; return 1; }
    if nginx_running; then ok "nginx 已在运行"; return 0; fi
    case "$INIT" in
        systemd)
            systemctl enable nginx >/dev/null 2>&1 || true
            systemctl start nginx >/dev/null 2>&1 || true ;;
        openrc)
            "$RC_UPDATE" add nginx default >/dev/null 2>&1 || true
            "$RC_SERVICE" nginx start >/dev/null 2>&1 || true ;;
        sysv)
            if [ -x /etc/init.d/nginx ]; then
                /etc/init.d/nginx start >/dev/null 2>&1 || true
            elif command -v service >/dev/null 2>&1; then
                service nginx start >/dev/null 2>&1 || true
            else
                "$NGINX_BIN" >/dev/null 2>&1 || true
            fi ;;
        *)
            "$NGINX_BIN" >/dev/null 2>&1 || true ;;
    esac
    if nginx_running; then
        ok "nginx 已启动"
        return 0
    fi
    warn "启动失败，请查看错误日志：$(_nginx_log_path error_log)"
    return 1
}

svc_stop(){
    nginx_available || { warn "本机没有 nginx"; return 1; }
    if ! nginx_running; then ok "nginx 本来就没在运行"; return 0; fi
    case "$INIT" in
        systemd) systemctl stop nginx >/dev/null 2>&1 || true ;;
        openrc)  "$RC_SERVICE" nginx stop >/dev/null 2>&1 || true ;;
        sysv)
            if [ -x /etc/init.d/nginx ]; then
                /etc/init.d/nginx stop >/dev/null 2>&1 || true
            else
                local pid
                pid="$(nginx_pid)"
                [ -n "$pid" ] && kill -QUIT "$pid" 2>/dev/null || true
            fi ;;
        *)
            local pid
            pid="$(nginx_pid)"
            [ -n "$pid" ] && kill -QUIT "$pid" 2>/dev/null || true ;;
    esac
    if nginx_running; then
        warn "停止失败，nginx 仍在运行"
        return 1
    fi
    ok "nginx 已停止"
    return 0
}

svc_restart(){
    nginx_available || { warn "本机没有 nginx"; return 1; }
    case "$INIT" in
        systemd)
            systemctl restart nginx >/dev/null 2>&1 || true ;;
        openrc)
            "$RC_SERVICE" nginx restart >/dev/null 2>&1 || true ;;
        sysv)
            if [ -x /etc/init.d/nginx ]; then
                /etc/init.d/nginx restart >/dev/null 2>&1 || true
            else
                svc_stop >/dev/null 2>&1 || true
                svc_start >/dev/null 2>&1 || true
            fi ;;
        *)
            svc_stop >/dev/null 2>&1 || true
            svc_start >/dev/null 2>&1 || true ;;
    esac
    if nginx_running; then ok "nginx 已重启"; return 0; fi
    warn "重启失败，请查看错误日志：$(_nginx_log_path error_log)"
    return 1
}

# ---------- 日志路径 ----------
_nginx_log_path(){
    local kind="$1" p=""
    if [ -r "$NGINX_MAIN_CONF" ]; then
        p="$(awk -v k="$kind" '$1==k && $2 ~ /^\// { sub(/;.*/,"",$2); print $2; exit }' "$NGINX_MAIN_CONF" 2>/dev/null)"
    fi
    if [ -z "$p" ]; then
        if [ "$kind" = "error_log" ]; then
            for p in /var/log/nginx/error.log /var/log/nginx/error_log /var/log/nginx.log; do
                [ -e "$p" ] && break
            done
        else
            for p in /var/log/nginx/access.log /var/log/nginx/access_log; do
                [ -e "$p" ] && break
            done
        fi
    fi
    printf '%s' "$p"
}

# ---------- 站点元数据 ----------
site_names(){
    local f b
    [ -d "$SITE_META_DIR" ] || return 0
    for f in "$SITE_META_DIR"/*.meta; do
        [ -e "$f" ] || continue
        b="${f##*/}"
        printf '%s\n' "${b%.meta}"
    done | sort
}

site_meta_load(){
    local name="$1" k v
    S_NAME=""; S_TYPE=""; S_DOMAIN=""; S_PORT=""; S_ROOT=""; S_UPSTREAM=""; S_WS="0"; S_SPA="0"; S_CREATED=""
    [ -f "$SITE_META_DIR/${name}.meta" ] || return 1
    while IFS='=' read -r k v; do
        case "$k" in
            NAME)     S_NAME="$v" ;;
            TYPE)     S_TYPE="$v" ;;
            DOMAIN)   S_DOMAIN="$v" ;;
            PORT)     S_PORT="$v" ;;
            ROOT)     S_ROOT="$v" ;;
            UPSTREAM) S_UPSTREAM="$v" ;;
            WS)       S_WS="$v" ;;
            SPA)      S_SPA="$v" ;;
            CREATED)  S_CREATED="$v" ;;
        esac
    done < "$SITE_META_DIR/${name}.meta"
    return 0
}

site_meta_write(){
    local name="$1" type="$2" domain="$3" port="$4" root="$5" upstream="$6" ws="$7" spa="${8:-0}"
    local f tmp
    mkdir -p "$SITE_META_DIR" 2>/dev/null || return 1
    f="$SITE_META_DIR/${name}.meta"
    tmp="$SITE_META_DIR/.${name}.meta.tmp"
    {
        printf 'NAME=%s\n' "$name"
        printf 'TYPE=%s\n' "$type"
        printf 'DOMAIN=%s\n' "$domain"
        printf 'PORT=%s\n' "$port"
        printf 'ROOT=%s\n' "$root"
        printf 'UPSTREAM=%s\n' "$upstream"
        printf 'WS=%s\n' "$ws"
        printf 'SPA=%s\n' "$spa"
        printf 'CREATED=%s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo unknown)"
    } > "$tmp" 2>/dev/null || return 1
    mv -f "$tmp" "$f" 2>/dev/null || return 1
    return 0
}

site_conf_file(){
    printf '%s/%s%s.conf' "$VHOST_DIR" "$SITE_CONF_PREFIX" "$1"
}

# 校验：名称 / 域名 / 端口 / 路径 / 后端地址
is_valid_name(){
    local n="$1"
    [ -n "$n" ] || return 1
    [ "${#n}" -le 40 ] || return 1
    case "$n" in
        [!A-Za-z0-9]*) return 1 ;;
        *[!A-Za-z0-9._-]*) return 1 ;;
    esac
    return 0
}

is_valid_domain(){
    local d="$1" t
    [ -n "$d" ] || return 1
    d="$(printf '%s' "$d" | tr ',' ' ' | tr -s ' ')"
    for t in $d; do
        case "$t" in
            *[!A-Za-z0-9._*-]*) return 1 ;;
        esac
        [ "${#t}" -le 253 ] || return 1
    done
    return 0
}

is_valid_port(){
    case "$1" in
        ''|*[!0-9]*|0*) return 1 ;;
    esac
    [ "${#1}" -le 5 ] || return 1
    [ "$1" -ge 1 ] 2>/dev/null && [ "$1" -le 65535 ] 2>/dev/null
}

# 端口是否正在被监听（TCP / TCP6）。ss 优先，缺失时读 /proc/net。
_port_listening(){
    local port="$1" hex=""
    hex="$(printf '%04X' "$port" 2>/dev/null || true)"
    [ -n "$hex" ] || return 1
    if command -v ss >/dev/null 2>&1; then
        if ss -ltn 2>/dev/null | awk -v p="$port" 'NR>1 { n=split($4,a,":"); if (a[n]==p) f=1 } END { exit(f?0:1) }'; then
            return 0
        fi
    fi
    if [ -r /proc/net/tcp ] || [ -r /proc/net/tcp6 ]; then
        if awk -v h=":$hex" 'NR>1 && $4=="0A" { n=length($2); if (substr($2,n-4)==h) f=1 } END { exit(f?0:1) }' /proc/net/tcp /proc/net/tcp6 2>/dev/null; then
            return 0
        fi
    fi
    return 1
}

# 取占用某端口的进程描述（ss -ltnp 优先，lsof 兜底；取不到输出空）
_port_owner(){
    local port="$1" out=""
    if command -v ss >/dev/null 2>&1; then
        out="$(ss -ltnp 2>/dev/null | awk -v p="$port" 'NR>1 { n=split($4,a,":"); if (a[n]==p) print $0 }' | sed -n 's/.*users:((\("[^"]*"\),pid=[0-9]*).*/\1/p' | head -n1)"
    fi
    if [ -z "$out" ] && command -v lsof >/dev/null 2>&1; then
        out="$(lsof -nP -iTCP:"$port" -sTCP:LISTEN 2>/dev/null | awk 'NR==2 { print $1 " pid=" $2 }')"
    fi
    printf '%s' "$out"
}

# 检查站点间冲突：同端口且域名有交集。有冲突输出对方站点名并返回 0，否则返回 1。
# 注意：内部会调用 site_meta_load 改写全局 S_*，调用方务必用 $(...) 子 shell 调用。
_site_port_conflict(){
    local port="$1" domain="$2" exclude="${3:-}" name a b hit=0
    for name in $(site_names); do
        [ "$name" = "$exclude" ] && continue
        site_meta_load "$name" || continue
        [ "$S_PORT" = "$port" ] || continue
        hit=0
        for a in $(printf '%s' "$domain" | tr ',' ' '); do
            for b in $(printf '%s' "$S_DOMAIN" | tr ',' ' '); do
                if [ "$a" = "$b" ]; then hit=1; break; fi
            done
            [ "$hit" = "1" ] && break
        done
        if [ "$hit" = "1" ]; then
            printf '%s' "$name"
            return 0
        fi
    done
    return 1
}

# 站点端口检查：通过返回 0；冲突/被占用且用户不继续返回 1（调用方应重问）
# $1 端口 $2 域名（逗号分隔） $3 排除的站点名（编辑/改端口时排除自己）
_port_check_for_site(){
    local port="$1" domain="$2" exclude="${3:-}" c="" owner=""
    c="$(_site_port_conflict "$port" "$domain" "$exclude" 2>/dev/null || true)"
    if [ -n "$c" ]; then
        warn "端口 ${port} 已被站点 ${c} 使用且域名重叠（${domain}），请换端口或改域名"
        return 1
    fi
    if _port_listening "$port"; then
        owner="$(_port_owner "$port" 2>/dev/null || true)"
        case "$owner" in
            *nginx*)
                # 端口正由 nginx 监听：同端口多站点按域名分流，合法
                return 0 ;;
        esac
        if [ -n "$owner" ]; then
            warn "端口 ${port} 已被其它进程占用（${owner}），nginx 可能无法监听该端口"
        else
            warn "端口 ${port} 已被占用（无法识别占用进程），nginx 可能无法监听该端口"
        fi
        _ask "  仍要使用端口 ${port}？输入 y 继续，其它重新输入： " || return 1
        case "$(trim "${_ASK_VALUE:-}")" in
            y|Y) return 0 ;;
            *)   return 1 ;;
        esac
    fi
    return 0
}

is_valid_path(){
    local p="$1"
    case "$p" in /*) ;; *) return 1 ;; esac
    [ "${#p}" -le 200 ] || return 1
    case "$p" in
        *[[:space:]]*|*";"*|*"{"*|*"}"*|*"'"*|*'"'*|*"\\"*|*"<"*|*">"*) return 1 ;;
    esac
    return 0
}

is_valid_upstream(){
    local u="$1"
    case "$u" in
        http://*|https://*) ;;
        *) return 1 ;;
    esac
    case "$u" in
        *[[:space:]]*|*";"*|*"{"*|*"}"*|*"'"*|*'"'*|*"\\"*|*"<"*|*">"*) return 1 ;;
    esac
    case "${u#http://}" in ''|/*) return 1 ;; esac
    case "${u#https://}" in ''|/*) return 1 ;; esac
    return 0
}

ipv6_enabled(){
    local v="1"
    if [ -r /proc/sys/net/ipv6/conf/all/disable_ipv6 ]; then
        v="$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 1)"
    fi
    [ "$v" = "0" ] || return 1
    [ -s /proc/net/if_inet6 ] || return 1
    return 0
}

# 根据站点记录渲染 nginx 站点配置到 stdout
site_render_conf(){
    local name="$1" domain_list slug ipv6=0
    site_meta_load "$name" || return 1
    domain_list="$(printf '%s' "$S_DOMAIN" | tr ',' ' ' | tr -s ' ')"
    domain_list="$(trim "$domain_list")"
    ipv6_enabled && ipv6=1
    printf '# managed by web.sh - site: %s (type: %s)\n' "$name" "$S_TYPE"
    printf '# 由 web.sh 生成；改站点请用 web.sh 菜单，不要手改本文件。\n'
    if [ "$S_TYPE" = "proxy" ]; then
        slug="$(printf '%s' "$name" | tr '.-' '__')"
        if [ "$S_WS" = "1" ]; then
            printf 'map $http_upgrade $web_ws_%s {\n' "$slug"
            printf '    default upgrade;\n'
            printf "    ''      close;\n"
            printf '}\n\n'
        fi
        printf 'server {\n'
        printf '    listen %s;\n' "$S_PORT"
        [ "$ipv6" = 1 ] && printf '    listen [::]:%s;\n' "$S_PORT"
        printf '    server_name %s;\n\n' "$domain_list"
        printf '    location / {\n'
        printf '        proxy_pass %s;\n' "$S_UPSTREAM"
        printf '        proxy_http_version 1.1;\n'
        printf '        proxy_set_header Host $host;\n'
        printf '        proxy_set_header X-Real-IP $remote_addr;\n'
        printf '        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;\n'
        printf '        proxy_set_header X-Forwarded-Proto $scheme;\n'
        if [ "$S_WS" = "1" ]; then
            printf '        proxy_set_header Upgrade $http_upgrade;\n'
            printf '        proxy_set_header Connection $web_ws_%s;\n' "$slug"
            printf '        proxy_read_timeout 3600s;\n'
            printf '        proxy_send_timeout 3600s;\n'
        else
            printf '        proxy_set_header Connection "";\n'
        fi
        printf '        proxy_connect_timeout 60s;\n'
        printf '    }\n'
        printf '}\n'
    else
        printf 'server {\n'
        printf '    listen %s;\n' "$S_PORT"
        [ "$ipv6" = 1 ] && printf '    listen [::]:%s;\n' "$S_PORT"
        printf '    server_name %s;\n\n' "$domain_list"
        printf '    root %s;\n' "$S_ROOT"
        printf '    index index.html index.htm;\n\n'
        printf '    location / {\n'
        if [ "${S_SPA:-0}" = "1" ]; then
            printf '        try_files $uri $uri/ /index.html;\n'
        else
            printf '        try_files $uri $uri/ =404;\n'
        fi
        printf '    }\n'
        printf '}\n'
    fi
    return 0
}

write_site_conf(){
    local name="$1" file
    [ -n "$VHOST_DIR" ] || detect_nginx_dir
    mkdir -p "$VHOST_DIR" 2>/dev/null || true
    file="$VHOST_DIR/${SITE_CONF_PREFIX}${name}.conf"
    if ! site_render_conf "$name" > "$file"; then
        rm -f "$file" 2>/dev/null || true
        return 1
    fi
    chmod 0644 "$file" 2>/dev/null || true
    _web_place_verify "$file" || return 1
    return 0
}

_site_counts(){
    local n conf
    SITE_TOTAL=0; SITE_ENABLED=0; SITE_DISABLED=0
    for n in $(site_names); do
        SITE_TOTAL=$((SITE_TOTAL + 1))
        conf="${VHOST_DIR}/${SITE_CONF_PREFIX}${n}.conf"
        if [ -f "$conf" ]; then
            SITE_ENABLED=$((SITE_ENABLED + 1))
        else
            SITE_DISABLED=$((SITE_DISABLED + 1))
        fi
    done
}

# 列出站点表格
list_sites(){
    local names name n=0 type domain port target status conf
    names="$(site_names)"
    if [ -z "$names" ]; then
        echo "  ${DIM}还没有 web.sh 管理的站点。${RESET}"
        return 0
    fi
    echo "  ${BOLD}$(_pad '#' 3) $(_pad '名称' 16) $(_pad '类型' 7) $(_pad '域名' 24) $(_pad '端口' 6) $(_pad '目标 / 目录' 30) 状态${RESET}"
    for name in $names; do
        n=$((n + 1))
        site_meta_load "$name" || continue
        type="$S_TYPE"; domain="$S_DOMAIN"; port="$S_PORT"
        if [ "$type" = "proxy" ]; then target="$S_UPSTREAM"; else target="$S_ROOT"; fi
        conf="${VHOST_DIR}/${SITE_CONF_PREFIX}${name}.conf"
        if [ -f "$conf" ]; then
            status="${GREEN}启用${RESET}"
        else
            status="${YELLOW}停用${RESET}"
        fi
        printf '  '
        _pad "$n" 3
        printf ' '
        _pad "$name" 16
        printf ' '
        _pad "$type" 7
        printf ' '
        _pad "$domain" 24
        printf ' '
        _pad "$port" 6
        printf ' '
        _pad "$target" 30
        printf ' %s\n' "$status"
    done
    return 0
}

# 列出站点并让用户选一个，结果写进 _PICKED_SITE
pick_site(){
    local names name i=0 choice k=0
    names="$(site_names)"
    if [ -z "$names" ]; then
        warn "还没有 web.sh 管理的站点"
        return 1
    fi
    echo
    for name in $names; do
        i=$((i + 1))
        site_meta_load "$name" || continue
        printf '  %s%2d%s  %s  %s%s%s\n' "$DIM" "$i" "$RESET" "$name" "$DIM" "$S_TYPE${S_DOMAIN:+ · $S_DOMAIN}" "$RESET"
    done
    echo
    while :; do
        _menu_read "${1:-选择站点编号： }" || return 1
        choice="$_MENU_INPUT"
        case "$choice" in
            q|Q|0) return 1 ;;
            ''|*[!0-9]*) _bad_choice "输入站点编号"; continue ;;
        esac
        if [ "$choice" -ge 1 ] 2>/dev/null && [ "$choice" -le "$i" ] 2>/dev/null; then
            k=0
            for name in $names; do
                k=$((k + 1))
                if [ "$k" = "$choice" ]; then
                    _PICKED_SITE="$name"
                    return 0
                fi
            done
        fi
        _bad_choice "输入 1-${i}"
    done
}

# 新建站点：$1 = static | proxy
create_site(){
    local type="$1" name="" domain="" port="" root="" upstream="" ws="0" spa="0"
    echo
    if [ "$type" = "static" ]; then
        echo "  ${BOLD}新建静态站点${RESET}"
    else
        echo "  ${BOLD}新建反向代理${RESET}"
    fi
    echo

    while :; do
        _ask "  站点名称（字母数字 . _ -，如 blog）： " || return
        name="$(trim "${_ASK_VALUE:-}")"
        [ -n "$name" ] || { warn "名称不能为空"; continue; }
        if ! is_valid_name "$name"; then
            warn "名称只能用字母、数字、. _ -，且以字母或数字开头（最长 40 字符）"
            continue
        fi
        if [ -f "$SITE_META_DIR/${name}.meta" ]; then
            warn "站点 ${name} 已存在"
            continue
        fi
        break
    done

    while :; do
        _ask "  域名（多个用逗号分隔，如 example.com,www.example.com）： " || return
        domain="$(trim "${_ASK_VALUE:-}")"
        if is_valid_domain "$domain"; then break; fi
        warn "域名格式不对（只能含字母数字 . _ - *，多个用逗号分隔）"
    done

    while :; do
        _ask "  监听端口（直接回车 = 80；每个站点可用不同端口）： " || return
        port="$(trim "${_ASK_VALUE:-}")"
        [ -n "$port" ] || port="80"
        if ! is_valid_port "$port"; then warn "端口必须是 1-65535 的数字"; continue; fi
        _port_check_for_site "$port" "$domain" "" || continue
        break
    done

    if [ "$type" = "static" ]; then
        while :; do
            _ask "  站点目录（直接回车 = /var/www/${name}）： " || return
            root="$(trim "${_ASK_VALUE:-}")"
            [ -n "$root" ] || root="/var/www/${name}"
            if is_valid_path "$root"; then break; fi
            warn "目录必须是以 / 开头的绝对路径，且不能含空格、分号或引号"
        done
        _ask "  单页应用（SPA）回退？输入 y 开启，其它关闭： " || return
        case "$(trim "${_ASK_VALUE:-}")" in
            y|Y) spa="1" ;;
            *)   spa="0" ;;
        esac
    else
        while :; do
            _ask "  后端地址（如 http://127.0.0.1:8080）： " || return
            upstream="$(trim "${_ASK_VALUE:-}")"
            if is_valid_upstream "$upstream"; then break; fi
            warn "后端地址必须以 http:// 或 https:// 开头，且不能含空格、分号或引号"
        done
        _ask "  启用 WebSocket 支持？输入 y 开启，其它关闭： " || return
        case "$(trim "${_ASK_VALUE:-}")" in
            y|Y) ws="1" ;;
            *)   ws="0" ;;
        esac
    fi

    echo
    kv "站点名称" "$name"
    kv "类型" "$type"
    kv "域名" "$domain"
    kv "监听端口" "$port"
    if [ "$type" = "static" ]; then
        kv "站点目录" "$root"
        kv "SPA 回退" "$([ "$spa" = "1" ] && echo 开启 || echo 关闭)"
    else
        kv "后端地址" "$upstream"
        kv "WebSocket" "$([ "$ws" = "1" ] && echo 开启 || echo 关闭)"
    fi
    echo
    _ask "确认创建？输入 y 确认，其它取消： " || { info "已取消"; return; }
    case "$(trim "${_ASK_VALUE:-}")" in
        y|Y) ;;
        *) info "已取消"; return ;;
    esac

    mkdir -p "$SITE_META_DIR" 2>/dev/null || { warn "无法创建 ${SITE_META_DIR}"; return 1; }
    if [ "$type" = "static" ]; then
        if ! mkdir -p "$root" 2>/dev/null; then
            warn "无法创建站点目录：$root"
            return 1
        fi
        if [ ! -f "$root/index.html" ]; then
            printf '<!doctype html>\n<html lang="zh-CN">\n<head>\n<meta charset="utf-8">\n<meta name="viewport" content="width=device-width, initial-scale=1">\n<title>%s</title>\n</head>\n<body>\n<h1>%s</h1>\n<p>web.sh static site</p>\n</body>\n</html>\n' "$name" "$name" > "$root/index.html" 2>/dev/null || true
        fi
    fi

    site_meta_write "$name" "$type" "$domain" "$port" "$root" "$upstream" "$ws" "$spa" || {
        warn "写站点记录失败"
        return 1
    }
    if ! write_site_conf "$name"; then
        rm -f "$SITE_META_DIR/${name}.meta" 2>/dev/null || true
        warn "生成站点配置失败"
        return 1
    fi
    if ! nginx_reload; then
        warn "nginx 加载失败，已回滚站点 ${name}"
        rm -f "$(site_conf_file "$name")" 2>/dev/null || true
        rm -f "$SITE_META_DIR/${name}.meta" 2>/dev/null || true
        nginx_reload >/dev/null 2>&1 || true
        return 1
    fi
    ok "站点 ${name} 已创建并生效"
    info "配置：$(site_conf_file "$name")"
}

edit_site(){
    local name="$1" new_domain new_port new_root new_upstream new_ws new_spa wsv
    local bak_meta bak_conf cur_conf disabled=0
    site_meta_load "$name" || return 1
    cur_conf="${VHOST_DIR}/${SITE_CONF_PREFIX}${name}.conf"
    [ -f "$SITE_DISABLED_DIR/${SITE_CONF_PREFIX}${name}.conf" ] && disabled=1
    echo
    echo "  ${BOLD}编辑站点：${name}${RESET}"
    echo "  ${DIM}直接回车 = 保持当前值${RESET}"

    _ask "  域名（当前：${S_DOMAIN}）： " || return
    new_domain="$(trim "${_ASK_VALUE:-}")"
    [ -n "$new_domain" ] || new_domain="$S_DOMAIN"
    is_valid_domain "$new_domain" || { warn "域名格式不对"; return 1; }

    while :; do
        _ask "  监听端口（当前：${S_PORT}）： " || return
        new_port="$(trim "${_ASK_VALUE:-}")"
        [ -n "$new_port" ] || new_port="$S_PORT"
        if ! is_valid_port "$new_port"; then warn "端口无效"; continue; fi
        [ "$new_port" = "$S_PORT" ] && break
        _port_check_for_site "$new_port" "$new_domain" "$name" || continue
        break
    done

    new_root="$S_ROOT"; new_upstream="$S_UPSTREAM"; new_ws="$S_WS"; new_spa="${S_SPA:-0}"
    if [ "$S_TYPE" = "static" ]; then
        _ask "  站点目录（当前：${S_ROOT}）： " || return
        new_root="$(trim "${_ASK_VALUE:-}")"
        [ -n "$new_root" ] || new_root="$S_ROOT"
        is_valid_path "$new_root" || { warn "目录无效"; return 1; }
        _ask "  SPA 回退（当前：$([ "${S_SPA:-0}" = "1" ] && echo 开启 || echo 关闭)；输入 y 开启 / n 关闭 / 回车保持）： " || return
        wsv="$(trim "${_ASK_VALUE:-}")"
        case "$wsv" in
            y|Y) new_spa="1" ;;
            n|N) new_spa="0" ;;
            '')  ;;
            *)   warn "无效输入，SPA 回退保持原值" ;;
        esac
    else
        _ask "  后端地址（当前：${S_UPSTREAM}）： " || return
        new_upstream="$(trim "${_ASK_VALUE:-}")"
        [ -n "$new_upstream" ] || new_upstream="$S_UPSTREAM"
        is_valid_upstream "$new_upstream" || { warn "后端地址无效"; return 1; }
        _ask "  WebSocket（当前：$([ "$S_WS" = "1" ] && echo 开启 || echo 关闭)；输入 y 开启 / n 关闭 / 回车保持）： " || return
        wsv="$(trim "${_ASK_VALUE:-}")"
        case "$wsv" in
            y|Y) new_ws="1" ;;
            n|N) new_ws="0" ;;
            '')  ;;
            *)   warn "无效输入，WebSocket 保持原值" ;;
        esac
    fi

    bak_meta="${SITE_META_DIR}/.${name}.meta.bak.$$"
    bak_conf="${VHOST_DIR}/.${name}.conf.bak.$$"
    cp -f "$SITE_META_DIR/${name}.meta" "$bak_meta" 2>/dev/null || true
    [ -f "$cur_conf" ] && cp -f "$cur_conf" "$bak_conf" 2>/dev/null || true

    if ! site_meta_write "$name" "$S_TYPE" "$new_domain" "$new_port" "$new_root" "$new_upstream" "$new_ws" "$new_spa"; then
        warn "写站点记录失败"
        rm -f "$bak_meta" "$bak_conf" 2>/dev/null || true
        return 1
    fi

    if [ "$disabled" = "1" ]; then
        mkdir -p "$SITE_DISABLED_DIR" 2>/dev/null || true
        if site_render_conf "$name" > "$SITE_DISABLED_DIR/${SITE_CONF_PREFIX}${name}.conf"; then
            rm -f "$bak_meta" "$bak_conf" 2>/dev/null || true
            ok "站点 ${name} 已更新（当前为停用状态，启用后生效）"
            return 0
        fi
        warn "生成配置失败，已恢复原记录"
        cp -f "$bak_meta" "$SITE_META_DIR/${name}.meta" 2>/dev/null || true
        rm -f "$bak_meta" "$bak_conf" 2>/dev/null || true
        return 1
    fi

    if ! write_site_conf "$name" || ! nginx_reload; then
        warn "应用失败，已恢复原配置"
        cp -f "$bak_meta" "$SITE_META_DIR/${name}.meta" 2>/dev/null || true
        if [ -f "$bak_conf" ]; then
            cp -f "$bak_conf" "$(site_conf_file "$name")" 2>/dev/null || true
        fi
        nginx_reload >/dev/null 2>&1 || true
        rm -f "$bak_meta" "$bak_conf" 2>/dev/null || true
        return 1
    fi
    rm -f "$bak_meta" "$bak_conf" 2>/dev/null || true
    ok "站点 ${name} 已更新"
}

toggle_site(){
    local name="$1" conf dis
    conf="$(site_conf_file "$name")"
    dis="$SITE_DISABLED_DIR/${SITE_CONF_PREFIX}${name}.conf"
    mkdir -p "$SITE_DISABLED_DIR" 2>/dev/null || true
    if [ -f "$conf" ]; then
        mv -f "$conf" "$dis" 2>/dev/null || { warn "停用失败：无法移动配置"; return 1; }
        if nginx_reload; then
            ok "站点 ${name} 已停用"
        else
            warn "重载失败，已恢复启用"
            mv -f "$dis" "$conf" 2>/dev/null || true
            nginx_reload >/dev/null 2>&1 || true
            return 1
        fi
    elif [ -f "$dis" ]; then
        mv -f "$dis" "$conf" 2>/dev/null || { warn "启用失败：无法移动配置"; return 1; }
        if ! _web_place_verify "$conf"; then
            warn "启用失败：配置位置不可用，已恢复停用"
            mv -f "$conf" "$dis" 2>/dev/null || true
            return 1
        fi
        conf="$(site_conf_file "$name")"
        if nginx_reload; then
            ok "站点 ${name} 已启用"
        else
            warn "重载失败，已恢复停用"
            mv -f "$conf" "$dis" 2>/dev/null || true
            nginx_reload >/dev/null 2>&1 || true
            return 1
        fi
    else
        warn "站点 ${name} 的配置文件不存在（可编辑站点重新生成）"
        return 1
    fi
}

delete_site(){
    local name="$1" conf dis
    site_meta_load "$name" || return 1
    conf="$(site_conf_file "$name")"
    dis="$SITE_DISABLED_DIR/${SITE_CONF_PREFIX}${name}.conf"
    echo
    kv "站点名称" "$name"
    kv "类型" "$S_TYPE"
    kv "域名" "$S_DOMAIN"
    kv "监听端口" "$S_PORT"
    if [ "$S_TYPE" = "static" ]; then
        kv "站点目录" "$S_ROOT"
    else
        kv "后端地址" "$S_UPSTREAM"
    fi
    echo
    _ask "确认删除站点 ${name}？输入 y 确认，其它取消： " || { info "已取消"; return; }
    case "$(trim "${_ASK_VALUE:-}")" in
        y|Y) ;;
        *) info "已取消"; return ;;
    esac
    rm -f "$conf" "$dis" 2>/dev/null || true
    rm -f "$SITE_META_DIR/${name}.meta" 2>/dev/null || true
    nginx_reload >/dev/null 2>&1 || true
    ok "站点 ${name} 已删除"
    if [ "$S_TYPE" = "static" ] && [ -d "$S_ROOT" ]; then
        _ask "同时删除站点目录 ${S_ROOT}？输入 y 确认，其它保留： " || return 0
        case "$(trim "${_ASK_VALUE:-}")" in
            y|Y)
                case "$S_ROOT" in
                    /|/var|/var/www|/srv|/usr|/usr/share|/usr/share/nginx|/etc)
                        warn "拒绝删除系统目录：$S_ROOT" ;;
                    /var/www/*|/srv/*|/usr/share/nginx/*)
                        rm -rf -- "$S_ROOT" 2>/dev/null && ok "已删除目录 ${S_ROOT}" || warn "删除目录失败：${S_ROOT}" ;;
                    *)
                        warn "为安全起见只自动删除 /var/www、/srv、/usr/share/nginx 下的目录；请手动处理：${S_ROOT}" ;;
                esac ;;
            *) info "已保留目录 ${S_ROOT}" ;;
        esac
    fi
    return 0
}

# ---------- 远程下载并部署静态包 ----------
# 通用装包（仅用于补 unzip 等解压依赖，装前会询问）
_pkg_install(){
    local pkg="$1" T=""
    T="$(_nginx_timeout_cmd)"
    case "$OS" in
        debian|ubuntu|armbian|raspbian)
            DEBIAN_FRONTEND=noninteractive $T apt-get update -y >/dev/null 2>&1 || true
            DEBIAN_FRONTEND=noninteractive $T apt-get install -y "$pkg" >/dev/null 2>&1 ;;
        centos|rhel|rocky|almalinux|fedora|amazon|ol)
            if command -v dnf >/dev/null 2>&1; then
                $T dnf install -y "$pkg" >/dev/null 2>&1
            else
                $T yum install -y "$pkg" >/dev/null 2>&1
            fi ;;
        alpine) $T apk add "$pkg" >/dev/null 2>&1 ;;
        arch|manjaro) $T pacman -Sy --noconfirm --needed "$pkg" >/dev/null 2>&1 ;;
        opensuse*|suse|sles) $T zypper --non-interactive install -y "$pkg" >/dev/null 2>&1 ;;
        *) return 1 ;;
    esac
}

# 下载到文件：curl 优先，wget 兜底；全部带硬超时，避免 getaddrinfo 卡死
_http_fetch(){
    local url="$1" out="$2"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --connect-timeout 15 --max-time 600 --retry 2 -o "$out" "$url" >/dev/null 2>&1
    elif command -v wget >/dev/null 2>&1; then
        wget -q --timeout=15 --tries=2 -O "$out" "$url" >/dev/null 2>&1
    else
        return 127
    fi
}

# 识别压缩包类型：先看魔数（可靠），再看 URL 扩展名（兜底，尤其未压缩 tar）
# 输出：zip / tar.gz / tar.xz / tar.bz2 / tar；无法识别返回 1
_detect_archive(){
    local f="$1" url="${2:-}" magic=""
    magic="$(od -An -tx1 -N4 "$f" 2>/dev/null | tr -d ' \n')"
    case "$magic" in
        504b*)           printf 'zip'; return 0 ;;
        1f8b*)           printf 'tar.gz'; return 0 ;;
        fd377a58*)       printf 'tar.xz'; return 0 ;;
        425a68*)         printf 'tar.bz2'; return 0 ;;
    esac
    case "$url" in
        *.zip|*.zip\?*|*.zip#*)         printf 'zip'; return 0 ;;
        *.tar.gz|*.tgz|*.tar.gz\?*)     printf 'tar.gz'; return 0 ;;
        *.tar.xz|*.txz|*.tar.xz\?*)     printf 'tar.xz'; return 0 ;;
        *.tar.bz2|*.tbz2|*.tar.bz2\?*)  printf 'tar.bz2'; return 0 ;;
        *.tar|*.tar\?*)                 printf 'tar'; return 0 ;;
    esac
    return 1
}

deploy_remote(){
    need_root
    local sname="" dest="" url="" tmp="" arc="" unpack="" entries="" top="" clean="0"
    local nfiles="" nsize="" has_index=0 rc=0 _it=""
    echo
    pick_site "选择要部署到的静态站点编号： " || return 0
    sname="$_PICKED_SITE"
    site_meta_load "$sname" || { warn "读取站点记录失败"; return 1; }
    if [ "$S_TYPE" != "static" ]; then
        warn "站点 ${sname} 不是静态站点（类型：${S_TYPE}），只能部署到静态站点"
        return 0
    fi
    dest="$S_ROOT"
    if [ -z "$dest" ]; then
        warn "站点 ${sname} 没有记录站点目录"
        return 1
    fi
    case "$dest" in
        /|/etc|/etc/*|/usr|/usr/bin|/usr/sbin|/bin|/sbin|/boot|/dev|/proc|/sys|/root|/var|/srv)
            warn "拒绝部署到系统目录：$dest"
            return 1 ;;
    esac
    echo
    kv "目标站点" "$sname"
    kv "域名" "$S_DOMAIN"
    kv "站点目录" "$dest"
    echo
    # 1) 输入 URL
    while :; do
        _ask "  压缩包 URL（http/https，支持 zip / tar.gz / tar.xz / tar.bz2 / tar）： " || return 0
        url="$(trim "${_ASK_VALUE:-}")"
        case "$url" in
            '') warn "URL 不能为空"; continue ;;
            http://*|https://*) ;;
            *) warn "只支持 http:// 或 https:// 开头的链接"; continue ;;
        esac
        case "$url" in
            *[[:space:]]*|*"'"*|*'"'*|*"\\"*)
                warn "URL 不能包含空格、引号或反斜杠"; continue ;;
        esac
        break
    done
    # 2) 下载工具
    if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
        warn "未找到 curl / wget，无法下载"
        _ask "  是否自动安装 curl？输入 y 安装，其它取消： " || return 0
        case "$(trim "${_ASK_VALUE:-}")" in
            y|Y)
                _pkg_install curl || true
                hash -r 2>/dev/null || true
                if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
                    warn "安装 curl 失败，请手动安装后重试"
                    return 1
                fi ;;
            *) info "已取消"; return 0 ;;
        esac
    fi
    # 3) 临时目录
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/webdeploy.XXXXXX" 2>/dev/null || true)"
    if [ -z "$tmp" ] || [ ! -d "$tmp" ]; then
        warn "无法创建临时目录（${TMPDIR:-/tmp}）"
        return 1
    fi
    info "正在下载：$url"
    if ! _http_fetch "$url" "$tmp/pkg"; then
        warn "下载失败（请检查链接、网络或代理设置）"
        rm -rf -- "$tmp" 2>/dev/null || true
        return 1
    fi
    if [ ! -s "$tmp/pkg" ]; then
        warn "下载结果为空，已中止"
        rm -rf -- "$tmp" 2>/dev/null || true
        return 1
    fi
    nsize="$(wc -c < "$tmp/pkg" 2>/dev/null | tr -d ' ')"
    info "下载完成：${nsize:-?} 字节"
    # 4) 识别格式
    arc="$(_detect_archive "$tmp/pkg" "$url" 2>/dev/null || true)"
    if [ -z "$arc" ]; then
        warn "无法识别压缩格式（支持 zip / tar.gz / tar.xz / tar.bz2 / tar）"
        rm -rf -- "$tmp" 2>/dev/null || true
        return 1
    fi
    kv "压缩格式" "$arc"
    # 5) 解压依赖（缺 unzip 时先问再装）
    if [ "$arc" = "zip" ] && ! command -v unzip >/dev/null 2>&1; then
        warn "未找到 unzip，无法解压 zip 包"
        _ask "  是否自动安装 unzip？输入 y 安装，其它取消： " || { rm -rf -- "$tmp" 2>/dev/null || true; return 0; }
        case "$(trim "${_ASK_VALUE:-}")" in
            y|Y)
                _pkg_install unzip || true
                hash -r 2>/dev/null || true
                if ! command -v unzip >/dev/null 2>&1; then
                    warn "安装 unzip 失败，请手动安装后重试"
                    rm -rf -- "$tmp" 2>/dev/null || true
                    return 1
                fi ;;
            *) info "已取消"; rm -rf -- "$tmp" 2>/dev/null || true; return 0 ;;
        esac
    fi
    # 6) 解压到临时目录
    unpack="$tmp/unpack"
    mkdir -p "$unpack" || { warn "创建临时解压目录失败"; rm -rf -- "$tmp" 2>/dev/null || true; return 1; }
    info "正在解压..."
    case "$arc" in
        zip)     unzip -q -o "$tmp/pkg" -d "$unpack" >/dev/null 2>&1 || rc=$? ;;
        tar.gz)  tar -xzf "$tmp/pkg" -C "$unpack" 2>/dev/null || rc=$? ;;
        tar.xz)  tar -xJf "$tmp/pkg" -C "$unpack" 2>/dev/null || rc=$? ;;
        tar.bz2) tar -xjf "$tmp/pkg" -C "$unpack" 2>/dev/null || rc=$? ;;
        tar)     tar -xf  "$tmp/pkg" -C "$unpack" 2>/dev/null || rc=$? ;;
    esac
    if [ "$rc" != "0" ]; then
        warn "解压失败（退出码 ${rc}）"
        case "$arc" in
            tar.xz)  info "可能缺少 xz，请先安装：apt install xz-utils / apk add xz" ;;
            tar.bz2) info "可能缺少 bzip2，请先安装：apt install bzip2 / apk add bzip2" ;;
            zip)     info "压缩包可能已损坏或不是标准 zip" ;;
        esac
        rm -rf -- "$tmp" 2>/dev/null || true
        return 1
    fi
    # 7) 单层顶级目录自动剥离（常见 dist/、build/、project-main/ 包裹）
    entries="$(find "$unpack" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' ')"
    if [ "$entries" = "1" ]; then
        top="$(find "$unpack" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | head -n1)"
        if [ -n "$top" ] && [ -d "$top" ]; then
            unpack="$top"
            info "检测到单层目录 $(basename "$top")，自动剥离外层"
        fi
    fi
    nfiles="$(find "$unpack" -type f 2>/dev/null | wc -l | tr -d ' ')"
    if [ "${nfiles:-0}" = "0" ]; then
        warn "压缩包里没有文件，已中止"
        rm -rf -- "$tmp" 2>/dev/null || true
        return 1
    fi
    kv "文件数量" "$nfiles"
    # 8) 清空还是合并
    _ask "  是否清空现有站点目录 ${dest} 后再部署？输入 y 清空，其它合并覆盖： " || { rm -rf -- "$tmp" 2>/dev/null || true; return 0; }
    case "$(trim "${_ASK_VALUE:-}")" in
        y|Y) clean="1" ;;
        *)   clean="0" ;;
    esac
    if [ "$clean" = "1" ]; then
        case "$dest" in
            /var/www/*|/srv/*|/usr/share/nginx/*)
                mkdir -p "$dest" 2>/dev/null || true
                for _it in "$dest"/* "$dest"/.[!.]* "$dest"/..?*; do
                    [ -e "$_it" ] || [ -L "$_it" ] || continue
                    rm -rf -- "$_it" 2>/dev/null || true
                done ;;
            *)
                warn "非标准站点目录，为安全只做合并覆盖（不清空）" ;;
        esac
    fi
    # 9) 部署
    mkdir -p "$dest" 2>/dev/null || { warn "无法创建站点目录：$dest"; rm -rf -- "$tmp" 2>/dev/null || true; return 1; }
    if ! cp -a "$unpack"/. "$dest"/ 2>/dev/null; then
        warn "复制文件到站点目录失败：$dest"
        rm -rf -- "$tmp" 2>/dev/null || true
        return 1
    fi
    chmod -R a+rX "$dest" 2>/dev/null || true
    rm -rf -- "$tmp" 2>/dev/null || true
    # 10) 结果
    if [ -f "$dest/index.html" ] || [ -f "$dest/index.htm" ]; then
        has_index=1
    fi
    echo
    ok "已部署 ${nfiles} 个文件到 ${dest}"
    if [ "$has_index" = "0" ]; then
        warn "目录下没有 index.html，访问可能 403/404；请确认压缩包内页面结构"
    fi
    info "站点地址：http://${S_DOMAIN}:${S_PORT}  （静态文件立即生效，无需重载 nginx）"
    return 0
}

# ---------- 端口 / 状态 / 日志 ----------
_listening_ports(){
    local out=""
    if command -v ss >/dev/null 2>&1; then
        out="$(ss -ltn 2>/dev/null | awk 'NR>1 { n=split($4,a,":"); print a[n] }' | sort -n -u | tr '\n' ' ')"
    fi
    if [ -z "$out" ]; then
        out="$(awk 'NR>1 && $4=="0A" { n=split($2,a,":"); print a[n] }' /proc/net/tcp /proc/net/tcp6 2>/dev/null | while read -r h; do [ -n "$h" ] && printf '%d\n' "0x$h" 2>/dev/null || true; done | sort -n -u | tr '\n' ' ')"
    fi
    out="${out% }"
    if [ -n "$out" ]; then printf '%s' "$out"; else printf '（无）'; fi
}

show_overview(){
    echo
    if [ "$IS_CONTAINER" = "1" ]; then
        kv "运行环境" "容器（LXC / Docker 等）"
    else
        kv "运行环境" "物理机 / 虚拟机"
    fi
    if nginx_available; then
        kv "nginx 版本" "$(nginx_version)"
        kv "可执行文件" "$NGINX_BIN"
    else
        kv "nginx" "${YELLOW}未安装${RESET}"
    fi
    kv "服务管理" "$(_init_label)"
    if [ "$INIT" = "none" ]; then
        kv "提示" "${YELLOW}无 init 管理：进程方式运行，容器/机器重启后需重新启动 nginx${RESET}"
    fi
    if nginx_available; then
        if nginx_running; then
            local pid
            pid="$(nginx_pid)"
            if [ -n "$pid" ]; then
                kv "运行状态" "$(status_dot 1) ${GREEN}运行中${RESET}  ${DIM}PID ${pid}${RESET}"
            else
                kv "运行状态" "$(status_dot 1) ${GREEN}运行中${RESET}"
            fi
        else
            kv "运行状态" "$(status_dot 0) ${RED}未运行${RESET}"
        fi
        kv "站点目录" "${VHOST_DIR:-未探测到}"
        _site_counts
        kv "web.sh 站点" "${SITE_TOTAL} 个  ${DIM}(启用 ${SITE_ENABLED} / 停用 ${SITE_DISABLED})${RESET}"
        kv "监听端口" "$(_listening_ports)"
        local _tout
        if _tout="$("$NGINX_BIN" -t 2>&1)"; then
            kv "配置校验" "${GREEN}通过${RESET}"
        else
            kv "配置校验" "${RED}失败${RESET}  ${DIM}(服务管理 → 5 查看详情)${RESET}"
        fi
        kv "错误日志" "$(_nginx_log_path error_log)"
    fi
}

show_log(){
    local kind="$1" p label
    p="$(_nginx_log_path "$kind")"
    if [ "$kind" = "error_log" ]; then label="错误日志"; else label="访问日志"; fi
    _clear
    panel "$label"
    echo "  ${DIM}${p}${RESET}"
    echo
    if [ -r "$p" ]; then
        tail -n 40 "$p"
    else
        warn "日志不存在或不可读：${p}"
    fi
    pause
}

# ---------- 菜单 ----------
install_menu(){
    need_root
    while :; do
        _clear
        panel "安装 / 卸载"
        if nginx_available; then
            kv "nginx" "已安装  ${GREEN}$(nginx_version)${RESET}"
            kv "路径" "$NGINX_BIN"
        else
            kv "nginx" "${YELLOW}未安装${RESET}"
        fi
        hr
        mi 1 "安装 nginx" "按当前发行版自动装包"
        mi 2 "卸载 nginx" "移除软件包与站点记录" "$RED"
        mi_back
        _menu_read "请选择： " || return
        case "$_MENU_INPUT" in
            1)
                if nginx_available; then
                    info "nginx 已安装：$(nginx_version)"
                    pause
                    continue
                fi
                info "正在安装 nginx（可能需要几分钟）…"
                if nginx_install; then
                    detect_nginx_dir
                    ok "nginx 安装完成：$(nginx_version)"
                    if nginx_reload; then
                        ok "nginx 已启动并加载默认配置"
                    else
                        warn "nginx 已安装但启动失败，请查看错误日志"
                    fi
                fi
                pause ;;
            2)
                if ! nginx_available; then
                    info "本机未安装 nginx，无需卸载"
                    pause
                    continue
                fi
                echo
                warn "卸载 nginx 会移除整个 nginx（含你自己在 /etc/nginx 下配置的其它站点）"
                info "同时会删除 web.sh 管理的全部站点配置与记录（${WEB_ETC}）；站点文件目录会保留"
                echo
                _ask "输入 DELETE 确认卸载，其它取消： " || { info "已取消"; pause; continue; }
                if [ "$(trim "${_ASK_VALUE:-}")" != "DELETE" ]; then
                    info "已取消"
                    pause
                    continue
                fi
                case "$INIT" in
                    systemd)
                        systemctl stop nginx >/dev/null 2>&1 || true
                        systemctl disable nginx >/dev/null 2>&1 || true ;;
                    openrc)
                        "$RC_SERVICE" nginx stop >/dev/null 2>&1 || true
                        "$RC_UPDATE" del nginx default >/dev/null 2>&1 || true ;;
                    sysv)
                        [ -x /etc/init.d/nginx ] && /etc/init.d/nginx stop >/dev/null 2>&1 || true ;;
                esac
                local n
                for n in $(site_names); do
                    rm -f "${VHOST_DIR}/${SITE_CONF_PREFIX}${n}.conf" 2>/dev/null || true
                done
                rm -f "$SITE_META_DIR"/*.meta "$SITE_DISABLED_DIR"/*.conf 2>/dev/null || true
                rmdir "$SITE_META_DIR" "$SITE_DISABLED_DIR" "$WEB_ETC" 2>/dev/null || true
                if nginx_uninstall; then
                    ok "nginx 已卸载"
                else
                    warn "nginx 卸载失败，请手动执行对应包管理器的卸载命令"
                fi
                detect_nginx_dir
                pause ;;
            q|Q|0) return ;;
            *) _bad_choice "输入 1 或 2" ;;
        esac
    done
}

service_menu(){
    need_root
    while :; do
        _clear
        panel "服务管理"
        if ! nginx_available; then
            warn "nginx 未安装"
            info "请先到主菜单 1 安装 nginx"
            pause
            return
        fi
        if nginx_running; then
            local pid
            pid="$(nginx_pid)"
            if [ -n "$pid" ]; then
                kv "运行状态" "$(status_dot 1) ${GREEN}运行中${RESET}  ${DIM}PID ${pid}${RESET}"
            else
                kv "运行状态" "$(status_dot 1) ${GREEN}运行中${RESET}"
            fi
        else
            kv "运行状态" "$(status_dot 0) ${RED}未运行${RESET}"
        fi
        kv "服务管理" "$(_init_label)"
        kv "nginx 版本" "$(nginx_version)"
        hr
        mi 1 "启动" "启动并设为开机自启"
        mi 2 "停止" "停止当前 nginx 进程"
        mi 3 "重启" "完全重启"
        mi 4 "重载" "不中断连接，重新加载配置"
        mi 5 "校验配置" "nginx -t 查看完整输出"
        mi_back
        _menu_read "请选择： " || return
        case "$_MENU_INPUT" in
            1) svc_start; pause ;;
            2) svc_stop; pause ;;
            3) svc_restart; pause ;;
            4) nginx_reload && ok "nginx 已重载" || true; pause ;;
            5) nginx_test; pause ;;
            q|Q|0) return ;;
            *) _bad_choice "输入 0-5" ;;
        esac
    done
}

site_menu(){
    need_root
    while :; do
        _clear
        panel "站点管理"
        if ! nginx_available; then
            warn "nginx 未安装"
            info "请先到主菜单 1 安装 nginx"
            pause
            return
        fi
        list_sites
        echo
        mi 1 "新建静态站点" "托管静态文件"
        mi 2 "新建反向代理" "转发到后端端口"
        mi 3 "远程部署" "下载压缩包并解压到站点"
        mi 4 "管理站点" "编辑 · 启停 · 配置 · 删除"
        mi_back
        _menu_read "请选择： " || return
        case "$_MENU_INPUT" in
            1) create_site static; pause ;;
            2) create_site proxy; pause ;;
            3) deploy_remote; pause ;;
            4) site_manage ;;
            q|Q|0) return ;;
            *) _bad_choice "输入 0-4" ;;
        esac
    done
}

# 单站点操作：编辑 / 启停 / 查看配置 / 删除
site_manage(){
    local name=""
    pick_site "选择要管理的站点编号： " || return 0
    name="$_PICKED_SITE"
    while :; do
        _clear
        site_meta_load "$name" || { warn "站点记录不存在"; return 1; }
        panel "站点 · ${name}"
        kv "类型" "$S_TYPE"
        kv "域名" "$S_DOMAIN"
        kv "端口" "$S_PORT"
        if [ "$S_TYPE" = "static" ]; then
            kv "目录" "$S_ROOT"
            kv "SPA" "$([ "${S_SPA:-0}" = "1" ] && echo 开启 || echo 关闭)"
        else
            kv "后端" "$S_UPSTREAM"
            kv "WebSocket" "$([ "$S_WS" = "1" ] && echo 开启 || echo 关闭)"
        fi
        if [ -f "$VHOST_DIR/${SITE_CONF_PREFIX}${name}.conf" ]; then
            kv "状态" "${GREEN}启用${RESET}"
        else
            kv "状态" "${YELLOW}停用${RESET}"
        fi
        hr
        mi 1 "编辑站点" "域名 · 端口 · 目录 / 后端"
        mi 2 "启用 / 停用" "停用保留记录与配置"
        mi 3 "查看配置" "生成的 nginx conf"
        mi 4 "删除站点" "移除配置与记录" "$RED"
        mi_back
        _menu_read "请选择： " || return 0
        case "$_MENU_INPUT" in
            1) edit_site "$name"; pause ;;
            2) toggle_site "$name"; pause ;;
            3)
                _clear
                panel "站点配置 · ${name}"
                if [ -f "$VHOST_DIR/${SITE_CONF_PREFIX}${name}.conf" ]; then
                    cat "$VHOST_DIR/${SITE_CONF_PREFIX}${name}.conf"
                elif [ -f "$SITE_DISABLED_DIR/${SITE_CONF_PREFIX}${name}.conf" ]; then
                    echo "  ${DIM}（站点已停用，以下为暂存的配置）${RESET}"
                    echo
                    cat "$SITE_DISABLED_DIR/${SITE_CONF_PREFIX}${name}.conf"
                else
                    warn "配置文件不存在：${VHOST_DIR}/${SITE_CONF_PREFIX}${name}.conf"
                fi
                echo
                pause ;;
            4)
                delete_site "$name"
                pause
                return 0 ;;
            q|Q|0) return 0 ;;
            *) _bad_choice "输入 0-4" ;;
        esac
    done
}

# ---------- 检测更新 ----------
# 版本比较：$1 > $2 返回 0（按点分段数值比较，支持 V0.1 / 1.2.3）
_ver_gt(){
    local a="${1#[Vv]}" b="${2#[Vv]}"
    awk -v a="$a" -v b="$b" 'BEGIN {
        na=split(a,A,"."); nb=split(b,B,".");
        n=(na>nb?na:nb);
        for(i=1;i<=n;i++){
            x=(i<=na?A[i]+0:0); y=(i<=nb?B[i]+0:0);
            if(x>y) exit 0;
            if(x<y) exit 1;
        }
        exit 1;
    }'
}

check_update(){
    local url="${UPDATE_URL:-}" tmp="" remote="" cur="$VERSION" real="" base=""
    echo
    if [ -z "$url" ]; then
        warn "未配置更新地址（UPDATE_URL 为空）"
        return 1
    fi
    case "$url" in
        *USER/REPO*|*你的*|*your*)
            warn "更新地址还是占位符"
            info "请把脚本里的 UPDATE_URL 改成你的 GitHub raw 地址"
            return 1 ;;
    esac
    info "当前版本：$cur"
    info "检查更新：$url"
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/webupdate.XXXXXX" 2>/dev/null || true)"
    if [ -z "$tmp" ] || [ ! -d "$tmp" ]; then
        warn "无法创建临时目录（${TMPDIR:-/tmp}）"
        return 1
    fi
    if ! _http_fetch "$url" "$tmp/web.sh"; then
        warn "无法获取远程脚本（请检查网络、链接或代理）"
        rm -rf -- "$tmp" 2>/dev/null || true
        return 1
    fi
    remote="$(sed -n 's/^VERSION="\([^"]*\)".*/\1/p' "$tmp/web.sh" 2>/dev/null | head -n1)"
    if [ -z "$remote" ]; then
        warn "远程脚本里没有找到 VERSION，更新地址可能不对"
        rm -rf -- "$tmp" 2>/dev/null || true
        return 1
    fi
    kv "最新版本" "$remote"
    if ! _ver_gt "$remote" "$cur"; then
        ok "已是最新版本"
        rm -rf -- "$tmp" 2>/dev/null || true
        return 0
    fi
    echo
    ok "发现新版本：$cur → $remote"
    _ask "  是否现在更新？输入 y 更新，其它取消： " || { rm -rf -- "$tmp" 2>/dev/null || true; return 0; }
    case "$(trim "${_ASK_VALUE:-}")" in
        y|Y) ;;
        *) info "已取消"; rm -rf -- "$tmp" 2>/dev/null || true; return 0 ;;
    esac
    if ! bash -n "$tmp/web.sh" 2>/dev/null; then
        warn "远程脚本语法校验失败，已中止更新"
        rm -rf -- "$tmp" 2>/dev/null || true
        return 1
    fi
    # 定位自身脚本文件：管道运行（curl | bash）时 $0 不是脚本文件
    real="$0"
    case "$real" in
        */*|*.sh) ;;
        *) real="" ;;
    esac
    if [ -z "$real" ] || [ ! -f "$real" ]; then
        warn "无法定位当前脚本文件（可能通过管道运行）"
        info "请先下载到文件再运行：curl -fsSL -o web.sh ${url} && bash web.sh"
        rm -rf -- "$tmp" 2>/dev/null || true
        return 1
    fi
    real="$(cd "$(dirname "$real")" 2>/dev/null && pwd)/$(basename "$real")"
    base="$(basename "$real")"
    cp -f "$real" "${real}.bak" 2>/dev/null || true
    if ! cp -f "$tmp/web.sh" "$real" 2>/dev/null; then
        warn "写入失败，原脚本未改动（备份在 ${real}.bak）"
        rm -rf -- "$tmp" 2>/dev/null || true
        return 1
    fi
    chmod +x "$real" 2>/dev/null || true
    rm -rf -- "$tmp" 2>/dev/null || true
    ok "已更新到 $remote（旧版备份在 ${real}.bak）"
    info "重新运行 bash ${base} 即可使用新版"
    return 0
}

# ---------- 端口管理 ----------
show_site_ports(){
    local names name n=0 st owner
    names="$(site_names)"
    if [ -z "$names" ]; then
        echo "  ${DIM}还没有站点${RESET}"
        return 0
    fi
    echo "  ${BOLD}$(_pad '#' 3) $(_pad '名称' 16) $(_pad '端口' 6) $(_pad '监听' 6) $(_pad '占用进程' 22) 域名${RESET}"
    for name in $names; do
        n=$((n + 1))
        site_meta_load "$name" || continue
        if _port_listening "$S_PORT"; then
            st="是"
            owner="$(_port_owner "$S_PORT" 2>/dev/null || true)"
            [ -n "$owner" ] || owner="?"
        else
            st="否"
            owner="-"
        fi
        printf '  '
        _pad "$n" 3
        printf ' '
        _pad "$name" 16
        printf ' '
        _pad "$S_PORT" 6
        printf ' '
        _pad "$st" 6
        printf ' '
        _pad "$owner" 22
        printf ' %s\n' "$S_DOMAIN"
    done
    return 0
}

# 修改指定站点端口：备份 → 写 meta → 重渲染 conf → 校验/重载 → 失败回滚
change_site_port(){
    local name="$1" cur_port="" new_port="" bak_meta="" bak_conf="" cur_conf="" disabled=0
    site_meta_load "$name" || return 1
    cur_port="$S_PORT"
    cur_conf="${VHOST_DIR}/${SITE_CONF_PREFIX}${name}.conf"
    [ -f "$SITE_DISABLED_DIR/${SITE_CONF_PREFIX}${name}.conf" ] && disabled=1
    echo
    kv "站点" "$name"
    kv "当前端口" "$cur_port"
    kv "域名" "$S_DOMAIN"
    while :; do
        _ask "  新的监听端口（直接回车取消）： " || return 0
        new_port="$(trim "${_ASK_VALUE:-}")"
        [ -n "$new_port" ] || { info "已取消"; return 0; }
        if ! is_valid_port "$new_port"; then warn "端口必须是 1-65535 的数字"; continue; fi
        [ "$new_port" = "$cur_port" ] && { info "端口未变化"; return 0; }
        _port_check_for_site "$new_port" "$S_DOMAIN" "$name" || continue
        break
    done

    bak_meta="${SITE_META_DIR}/.${name}.meta.bak.$$"
    bak_conf="${VHOST_DIR}/.${name}.conf.bak.$$"
    cp -f "$SITE_META_DIR/${name}.meta" "$bak_meta" 2>/dev/null || true
    [ -f "$cur_conf" ] && cp -f "$cur_conf" "$bak_conf" 2>/dev/null || true

    if ! site_meta_write "$name" "$S_TYPE" "$S_DOMAIN" "$new_port" "$S_ROOT" "$S_UPSTREAM" "$S_WS" "${S_SPA:-0}"; then
        warn "写站点记录失败"
        rm -f "$bak_meta" "$bak_conf" 2>/dev/null || true
        return 1
    fi

    if [ "$disabled" = "1" ]; then
        mkdir -p "$SITE_DISABLED_DIR" 2>/dev/null || true
        if site_render_conf "$name" > "$SITE_DISABLED_DIR/${SITE_CONF_PREFIX}${name}.conf"; then
            rm -f "$bak_meta" "$bak_conf" 2>/dev/null || true
            ok "站点 ${name} 端口已改为 ${new_port}（当前为停用状态，启用后生效）"
            return 0
        fi
        warn "生成配置失败，已恢复原记录"
        cp -f "$bak_meta" "$SITE_META_DIR/${name}.meta" 2>/dev/null || true
        rm -f "$bak_meta" "$bak_conf" 2>/dev/null || true
        return 1
    fi

    if ! write_site_conf "$name" || ! nginx_reload; then
        warn "应用失败，已恢复原配置"
        cp -f "$bak_meta" "$SITE_META_DIR/${name}.meta" 2>/dev/null || true
        if [ -f "$bak_conf" ]; then
            cp -f "$bak_conf" "$(site_conf_file "$name")" 2>/dev/null || true
        fi
        nginx_reload >/dev/null 2>&1 || true
        rm -f "$bak_meta" "$bak_conf" 2>/dev/null || true
        return 1
    fi
    rm -f "$bak_meta" "$bak_conf" 2>/dev/null || true
    ok "站点 ${name} 端口已改为 ${new_port}（记得在防火墙 / 安全组放行该端口）"
    return 0
}

check_port_conflicts(){
    local names name c="" owner="" conflicts=0 other=0
    names="$(site_names)"
    echo
    echo "  ${BOLD}端口冲突检查${RESET}"
    if [ -z "$names" ]; then
        echo "  ${DIM}还没有站点${RESET}"
        return 0
    fi
    for name in $names; do
        site_meta_load "$name" || continue
        c="$(_site_port_conflict "$S_PORT" "$S_DOMAIN" "$name" 2>/dev/null || true)"
        if [ -n "$c" ]; then
            # 同一对冲突只报一次（按名称取较小者输出）
            if [ "$(printf '%s\n%s\n' "$name" "$c" | sort | head -n1)" = "$name" ]; then
                warn "站点 ${name} 与 ${c} 端口相同（${S_PORT}）且域名重叠，nginx 只会命中先加载的那个"
                conflicts=$((conflicts + 1))
            fi
        fi
    done
    for name in $names; do
        site_meta_load "$name" || continue
        if _port_listening "$S_PORT"; then
            owner="$(_port_owner "$S_PORT" 2>/dev/null || true)"
            case "$owner" in
                ''|*nginx*) ;;
                *) warn "站点 ${name} 端口 ${S_PORT} 被其它进程占用：${owner}"
                   other=$((other + 1)) ;;
            esac
        fi
    done
    if [ "$conflicts" = "0" ] && [ "$other" = "0" ]; then
        ok "未发现端口冲突（站点间无同端口域名重叠，端口未被非 nginx 进程占用）"
    fi
    return 0
}

port_menu(){
    need_root
    while :; do
        _clear
        panel "端口管理"
        show_site_ports
        echo
        mi 1 "修改端口" "为站点换一个监听端口"
        mi 2 "监听端口" "当前系统所有 TCP 监听端口"
        mi 3 "冲突检查" "同端口域名重叠 / 进程占用"
        mi_back
        _menu_read "请选择： " || return
        case "$_MENU_INPUT" in
            1)
                if pick_site "选择要修改端口的站点编号： "; then
                    change_site_port "$_PICKED_SITE"
                    pause
                fi ;;
            2)
                _clear
                panel "系统监听端口"
                echo "  $(_listening_ports)"
                echo
                pause ;;
            3)
                _clear
                panel "端口冲突检查"
                check_port_conflicts
                echo
                pause ;;
            q|Q|0) return ;;
            *) _bad_choice "输入 0-3" ;;
        esac
    done
}

status_menu(){
    while :; do
        _clear
        panel "状态与日志"
        show_overview
        echo
        mi 1 "错误日志" "最近 40 行"
        mi 2 "访问日志" "最近 40 行"
        mi_back
        _menu_read "请选择： " || return
        case "$_MENU_INPUT" in
            1) show_log error_log ;;
            2) show_log access_log ;;
            q|Q|0) return ;;
            *) _bad_choice "输入 1 或 2" ;;
        esac
    done
}

menu(){
    need_root
    while :; do
        _clear
        local env_tag=""
        [ "$IS_CONTAINER" = "1" ] && env_tag=" · 容器"
        printf '  %sWeb.sh%s  %s·%s  %s%s%s  %s·%s  %snginx 管理%s%s\n' \
            "$BOLD" "$RESET" "$DIM" "$RESET" "$CYAN" "$VERSION" "$RESET" "$DIM" "$RESET" "$DIM" "$RESET" "$env_tag"
        echo
        if nginx_available; then
            if nginx_running; then
                kv "nginx" "$(status_dot 1) ${GREEN}运行中${RESET}  ${DIM}$(nginx_version)${RESET}"
            else
                kv "nginx" "$(status_dot 0) ${RED}未运行${RESET}  ${DIM}$(nginx_version)${RESET}"
            fi
            _site_counts
            kv "站点" "${SITE_TOTAL} 个  ${DIM}(启用 ${SITE_ENABLED} / 停用 ${SITE_DISABLED})${RESET}  ${DIM}· ${VHOST_DIR}${RESET}"
        else
            kv "nginx" "${YELLOW}未安装${RESET}  ${DIM}选 1 安装${RESET}"
        fi
        echo
        hr
        echo
        mi 1 "安装 / 卸载" "管理 nginx 软件包"
        mi 2 "服务管理" "启动 · 停止 · 重启 · 重载"
        mi 3 "站点管理" "新建 · 部署 · 管理"
        mi 4 "端口管理" "查看 · 修改 · 冲突检查"
        mi 5 "状态与日志" "运行状态 · 日志"
        mi 6 "检测更新" "从 GitHub 检查新版本"
        echo
        mi 0 "退出"
        echo
        echo "  ${DIM}快捷${RESET}  ${BOLD}r${RESET} ${DIM}重载${RESET}  ${DIM}·${RESET}  ${BOLD}t${RESET} ${DIM}校验${RESET}  ${DIM}·${RESET}  ${BOLD}q${RESET} ${DIM}退出${RESET}"
        echo
        _menu_read "请选择： " || exit 0
        case "$_MENU_INPUT" in
            1) install_menu ;;
            2) service_menu ;;
            3) site_menu ;;
            4) port_menu ;;
            5) status_menu ;;
            6) check_update; pause ;;
            r|R) _clear; nginx_reload && ok "nginx 已重载" || true; pause ;;
            t|T) _clear; nginx_test; pause ;;
            q|Q|0) exit 0 ;;
            *) _bad_choice "输入 0-6，或 r/t/q" ;;
        esac
    done
}

usage(){
    cat <<EOF
web.sh $VERSION — 独立 nginx 管理脚本（安装 / 启停 / 站点 / 反向代理）

用法：
  bash web.sh              打开管理菜单（推荐 root）
  bash web.sh status       查看运行状态
  bash web.sh list         列出 web.sh 管理的站点
  bash web.sh start        启动 nginx（需 root）
  bash web.sh stop         停止 nginx（需 root）
  bash web.sh restart      重启 nginx（需 root）
  bash web.sh test         校验 nginx 配置
  bash web.sh reload       重载 nginx（需 root）
  bash web.sh check-update 检测更新（需先配置 UPDATE_URL）
  bash web.sh version      查看版本
  bash web.sh help         显示帮助

说明：
  · 站点记录存放在 ${SITE_META_DIR}，生成的配置写入 nginx 的 http include 目录
    （文件名 web-<name>.conf），不会改动你手写的其它站点。
  · 静态站点默认目录 /var/www/<name>；新建/编辑静态站点时可开启 SPA 回退
    （try_files $uri $uri/ /index.html），适合 Vue / React 等前端打包产物。
  · 站点管理 → 3 远程部署：输入压缩包 URL（zip / tar.gz / tar.xz / tar.bz2 / tar），
    下载解压后自动剥离单层目录，部署到所选静态站点目录（可选清空或合并覆盖）。
  · 每个站点可监听不同端口（listen <port>，默认 80）；创建/编辑/改端口时自动检查
    站点间同端口域名重叠、端口被非 nginx 进程占用（占用时询问是否继续）。
    主菜单 4「端口管理」可查看站点端口占用、修改站点端口、一键冲突检查。
  · 反向代理支持 WebSocket。
  · 适配 LXC 容器：无 systemd 时自动改用 /etc/init.d/nginx 或直接进程方式，
    无 init 环境下容器重启后需重新启动 nginx。
  · 卸载 nginx 会移除整个 nginx 软件包（含你自己配置的其它站点），需输入 DELETE 确认。
  · 检测更新：主菜单 6 或 bash web.sh check-update；需把脚本里的 UPDATE_URL 改成你的
    GitHub raw 地址（如 https://raw.githubusercontent.com/USER/REPO/main/web.sh）。
EOF
}

main(){
    detect_os
    detect_nginx_dir
    refresh_nginx_bin
    case "${1:-}" in
        "") menu ;;
        help|-h|--help) usage ;;
        version|-V|--version) printf 'web.sh %s\n' "$VERSION" ;;
        status) show_overview ;;
        list) list_sites ;;
        start) need_root; svc_start ;;
        stop) need_root; svc_stop ;;
        restart) need_root; svc_restart ;;
        test) nginx_test ;;
        reload) need_root; nginx_reload && ok "nginx 已重载" || exit 1 ;;
        check-update|update) check_update ;;
        *) usage; exit 1 ;;
    esac
}

# 允许测试时 source（WEB_LIB=1）而不自动执行主流程
if [ "${WEB_LIB:-0}" != "1" ]; then
    main "$@"
fi
