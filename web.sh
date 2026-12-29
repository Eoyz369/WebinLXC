#!/bin/sh
# web.sh V0.17 - nginx 管理脚本（安装 / 启停 / 网站 / 反向代理 / 部署 / 端口）

if [ -z "${BASH_VERSION:-}" ]; then
    _web_bash=""
    for _c in /bin/bash /usr/bin/bash /usr/local/bin/bash /opt/homebrew/bin/bash /bin/sh; do
        [ -x "$_c" ] && { _web_bash="$_c"; break; }
    done
    case "$_web_bash" in
        *bash) : ;;
        *) echo "错误：未找到 bash，本脚本需要 bash 运行（请先安装：apt install bash / apk add bash）" >&2; exit 1 ;;
    esac
    _web_self="$0"
    _web_target="$_web_self"
    _web_from_pipe=0
    case "$_web_target" in
        /dev/fd/*|/proc/self/fd/*|/dev/stdin|/dev/stdin/*|-)
            _web_tmp="$(mktemp /tmp/web.sh.XXXXXX 2>/dev/null || printf '/tmp/web.sh.%s' "$$")"
            if cat "$_web_self" > "$_web_tmp" 2>/dev/null && [ -s "$_web_tmp" ]; then
                _web_target="$_web_tmp"
                _web_from_pipe=1
            else
                rm -f "$_web_tmp" 2>/dev/null
                echo "错误：无法读取脚本内容（\$0=$_web_self）。" >&2
                echo "请改用：bash ./web.sh  执行。" >&2
                exit 1
            fi
            ;;
        /*) : ;;
        */*) _web_target="$(cd "$(dirname "$_web_target")" 2>/dev/null && pwd)/$(basename "$_web_target")" ;;
        *)   _web_target="$(pwd)/$_web_target" ;;
    esac
    if [ -r "$_web_target" ] && [ "$(tr -cd '\r' < "$_web_target" 2>/dev/null | wc -c)" -gt 0 ] 2>/dev/null; then
        if tr -d '\r' < "$_web_target" > "${_web_target}.lf.tmp" 2>/dev/null; then
            cat "${_web_target}.lf.tmp" > "$_web_target" 2>/dev/null || true
            chmod 0755 "$_web_target" 2>/dev/null || true
            rm -f "${_web_target}.lf.tmp" 2>/dev/null
            printf '\033[33m⚠ 检测到 CRLF 行尾，已自动转换为 LF\033[0m\n'
        fi
    fi
    if [ ! -r "$_web_target" ]; then
        echo "错误：无法重新以 bash 运行本脚本（\$0=$_web_self）。" >&2
        echo "请改用：bash ./web.sh  执行。" >&2
        exit 1
    fi
    [ "$_web_from_pipe" = "1" ] && export WEB_FROM_PIPE=1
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

set -u
if [ -n "${BASH_VERSION:-}" ]; then
    set -o pipefail
fi
export LANG=C.UTF-8 LC_ALL=C.UTF-8

VERSION="V0.17"

# ---------- 更新地址 ----------
UPDATE_URL="https://raw.githubusercontent.com/Eoyz369/WebinLXC/main/web.sh"

# ---------- 路径常量 ----------
WEB_ETC="/etc/web.sh"                          # web.sh 自己的数据目录
SITE_META_DIR="${WEB_ETC}/sites"               # 网站记录（<name>.meta）
SITE_DISABLED_DIR="${WEB_ETC}/disabled"        # 停用网站的 conf 暂存
BACKUP_DIR="${WEB_ETC}/backups"                # 网站备份
NGINX_MAIN_CONF="/etc/nginx/nginx.conf"
NGINX_INSTALL_LOG="/tmp/web-sh-nginx-install.log"
NGINX_UNINSTALL_LOG="/tmp/web-sh-nginx-uninstall.log"
SITE_CONF_PREFIX="web-"                        # 网站配置文件名前缀：web-<name>.conf

# ---------- 全局状态（set -u 下先声明） ----------
OS="unknown"; VER=""; INIT="none"
RC_SERVICE=""; RC_UPDATE=""
IS_CONTAINER=0
NGINX_BIN=""
VHOST_DIR=""
S_NAME=""; S_TYPE=""; S_DOMAIN=""; S_PORT=""; S_ROOT=""; S_UPSTREAM=""; S_WS="0"; S_SPA="0"; S_CREATED=""
SITE_TOTAL=0; SITE_ENABLED=0; SITE_DISABLED=0
_MENU_INPUT=""; _ASK_VALUE=""; _PICKED_SITE=""; _DW=0
_BK_LIST=()
_DL_PORT=""; _DL_FILE=""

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
    printf '  %s%s)%s  ' "$DIM" "$no" "$RESET"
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
mi_back(){ printf '  %s0)%s  %s返回（q）%s\n' "$DIM" "$RESET" "$DIM" "$RESET"; }
section(){ printf '  %s── %s ──%s\n' "$DIM" "$1" "$RESET"; }

mi2(){
    local n1="$1" t1="$2" n2="${3:-}" t2="${4:-}" pad
    printf '  %s%s)%s  %s%s%s' "$DIM" "$n1" "$RESET" "$BOLD" "$t1" "$RESET"
    if [ -n "$n2" ]; then
        dwcalc "$t1"
        pad=$(( 26 - _DW )); [ "$pad" -lt 1 ] && pad=1
        printf '%*s  %s%s)%s  %s%s%s' "$pad" "" "$DIM" "$n2" "$RESET" "$BOLD" "$t2" "$RESET"
    fi
    printf '\n'
}

_local_ip(){
    local ip=""
    if command -v hostname >/dev/null 2>&1; then
        ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
    fi
    if [ -z "$ip" ] && command -v ip >/dev/null 2>&1; then
        ip="$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n1)"
    fi
    printf '%s' "$ip"
}

_site_at(){
    local idx="$1" i=0 n
    for n in $(site_names); do
        i=$((i + 1))
        if [ "$i" = "$idx" ]; then
            _PICKED_SITE="$n"
            return 0
        fi
    done
    return 1
}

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

# 网站配置候选目录（探测失手时依次重试）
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
            ok "网站配置改放到 ${target}（原目录的 nginx 上下文不允许 server）"
            return 0
        fi
        rm -f "$target" 2>/dev/null || true
        cp -f "$tmp" "$cur" 2>/dev/null || true
    done
    rm -f "$tmp" 2>/dev/null || true
    rm -f "$cur" 2>/dev/null || true
    warn "nginx 各候选目录都放不下网站配置，已删除 ${cur} 以免拖垮 nginx"
    info "请确认 vhost 目录：grep -n 'include' /etc/nginx/nginx.conf"
    return 1
}

# ---------- nginx 安装 / 卸载 / 服务控制 ----------
_nginx_timeout_cmd(){
    if command -v timeout >/dev/null 2>&1; then printf 'timeout 600'; fi
}

_apt_dpkg_opts="-o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold -o Dpkg::Use-Pty=0"

_bar(){
    local n="$1" total=20 s="" i=0
    [ "$n" -gt "$total" ] && n="$total"
    [ "$n" -lt 0 ] && n=0
    while [ "$i" -lt "$n" ]; do s="${s}#"; i=$((i + 1)); done
    while [ "$i" -lt "$total" ]; do s="${s}-"; i=$((i + 1)); done
    printf '%s' "$s"
}

_run_progress(){
    local msg="$1" log="$2" rc=0 pid=0 start=0 elapsed=0 n=0 hint=""
    shift 2
    if [ ! -t 1 ]; then
        printf '  → %s\n' "$msg"
        "$@" </dev/null >>"$log" 2>&1
        return $?
    fi
    ( "$@" </dev/null >>"$log" 2>&1 ) &
    pid=$!
    start=$SECONDS
    while kill -0 "$pid" 2>/dev/null; do
        elapsed=$((SECONDS - start))
        n=$((elapsed % 21))
        hint="$(tail -n 1 "$log" 2>/dev/null | tr -d '\r' | cut -c1-46)"
        printf '\r\033[K  → %s  [%s] %3ds  %s' "$msg" "$(_bar "$n")" "$elapsed" "$hint"
        sleep 0.2 2>/dev/null || sleep 1
    done
    wait "$pid" 2>/dev/null || rc=$?
    elapsed=$((SECONDS - start))
    if [ "$rc" = "0" ]; then
        printf '\r\033[K  %s✓%s %s  [%s] %ds\n' "$GREEN" "$RESET" "$msg" "$(_bar 20)" "$elapsed"
    else
        printf '\r\033[K  %s✗%s %s  [%s] %ds\n' "$RED" "$RESET" "$msg" "$(_bar 20)" "$elapsed"
    fi
    return "$rc"
}

nginx_install(){
    local log="$NGINX_INSTALL_LOG" rc=0 T=""
    T="$(_nginx_timeout_cmd)"
    : > "$log" 2>/dev/null || true
    case "$OS" in
        debian|ubuntu|armbian|raspbian)
            _run_progress "更新软件源" "$log" env DEBIAN_FRONTEND=noninteractive $T apt-get update -y || true
            _run_progress "下载并安装 nginx" "$log" env DEBIAN_FRONTEND=noninteractive $T apt-get install -y $_apt_dpkg_opts nginx || rc=$? ;;
        centos|rhel|rocky|almalinux|fedora|amazon|ol)
            if command -v dnf >/dev/null 2>&1; then
                _run_progress "安装 nginx" "$log" $T dnf install -y nginx || rc=$?
            elif command -v yum >/dev/null 2>&1; then
                _run_progress "安装 epel 源" "$log" $T yum install -y epel-release || true
                _run_progress "安装 nginx" "$log" $T yum install -y nginx || rc=$?
            else
                return 1
            fi ;;
        alpine)
            _run_progress "安装 nginx" "$log" $T apk add nginx || rc=$? ;;
        arch|manjaro)
            _run_progress "安装 nginx" "$log" $T pacman -Sy --noconfirm --needed nginx || rc=$? ;;
        opensuse*|suse|sles)
            _run_progress "安装 nginx" "$log" $T zypper --non-interactive install -y nginx || rc=$? ;;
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
            _run_progress "卸载 nginx 软件包" "$log" env DEBIAN_FRONTEND=noninteractive $T apt-get autoremove -y $_apt_dpkg_opts nginx || rc=$? ;;
        centos|rhel|rocky|almalinux|fedora|amazon|ol)
            if command -v dnf >/dev/null 2>&1; then
                _run_progress "卸载 nginx 软件包" "$log" $T dnf remove -y nginx || rc=$?
            elif command -v yum >/dev/null 2>&1; then
                _run_progress "卸载 nginx 软件包" "$log" $T yum remove -y nginx || rc=$?
            else
                return 1
            fi ;;
        alpine)
            _run_progress "卸载 nginx 软件包" "$log" $T apk del nginx || rc=$? ;;
        arch|manjaro)
            _run_progress "卸载 nginx 软件包" "$log" $T pacman -R --noconfirm nginx || rc=$? ;;
        opensuse*|suse|sles)
            _run_progress "卸载 nginx 软件包" "$log" $T zypper --non-interactive remove -y nginx || rc=$? ;;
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
        systemctl is-active --quiet nginx 2>/dev/null && return 0
    elif [ "$INIT" = "openrc" ] && [ -n "$RC_SERVICE" ]; then
        "$RC_SERVICE" nginx status >/dev/null 2>&1 && return 0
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
            systemctl start nginx >/dev/null 2>&1 || true
            if ! nginx_running && [ -x /etc/init.d/nginx ]; then
                /etc/init.d/nginx start >/dev/null 2>&1 || true
            fi
            if ! nginx_running; then
                "$NGINX_BIN" >/dev/null 2>&1 || true
            fi ;;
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

# ---------- 网站元数据 ----------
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
    local n="$1" i c code
    [ -n "$n" ] || return 1
    [ "${#n}" -le 40 ] || return 1
    case "$n" in
        .*|-*|*/*|*[[:space:]]*|*[[:cntrl:]]*) return 1 ;;
    esac
    for ((i = 0; i < ${#n}; i++)); do
        c="${n:i:1}"
        case "$c" in
            [A-Za-z0-9._-]) ;;
            *)
                code="$(printf '%d' "'$c" 2>/dev/null || echo 0)"
                [ "$code" -ge 128 ] 2>/dev/null || return 1
                ;;
        esac
    done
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

# 检查网站间冲突：同端口且域名有交集。有冲突输出对方网站名并返回 0，否则返回 1。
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

# 网站端口检查：通过返回 0；冲突/被占用且用户不继续返回 1（调用方应重问）
# $1 端口 $2 域名（逗号分隔） $3 排除的网站名（编辑/改端口时排除自己）
_port_check_for_site(){
    local port="$1" domain="$2" exclude="${3:-}" c="" owner=""
    c="$(_site_port_conflict "$port" "$domain" "$exclude" 2>/dev/null || true)"
    if [ -n "$c" ]; then
        warn "端口 ${port} 已被网站 ${c} 使用且域名重叠（${domain}），请换端口或改域名"
        return 1
    fi
    if _port_listening "$port"; then
        owner="$(_port_owner "$port" 2>/dev/null || true)"
        case "$owner" in
            *nginx*)
                # 端口正由 nginx 监听：同端口多网站按域名分流，合法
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

_random_port(){
    local p n=0 domain="${1:-}" exclude="${2:-}"
    while [ "$n" -lt 200 ]; do
        if [ -r /dev/urandom ]; then
            p="$(od -An -N2 -tu2 /dev/urandom 2>/dev/null | tr -dc '0-9')"
        fi
        [ -n "$p" ] || p="${RANDOM:-$$}"
        p=$(( 10000 + p % 20000 ))
        if ! _port_listening "$p" && [ -z "$(_site_port_conflict "$p" "$domain" "$exclude" 2>/dev/null || true)" ]; then
            printf '%s' "$p"
            return 0
        fi
        n=$((n + 1))
    done
    return 1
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

# 根据网站记录渲染 nginx 网站配置到 stdout
site_render_conf(){
    local name="$1" domain_list slug ipv6=0
    site_meta_load "$name" || return 1
    domain_list="$(printf '%s' "$S_DOMAIN" | tr ',' ' ' | tr -s ' ')"
    domain_list="$(trim "$domain_list")"
    ipv6_enabled && ipv6=1
    printf '# managed by web.sh - site: %s (type: %s)\n' "$name" "$S_TYPE"
    printf '# 由 web.sh 生成；改网站请用 web.sh 菜单，不要手改本文件。\n'
    if [ "$S_TYPE" = "proxy" ]; then
        slug="$(printf '%s' "$name" | tr -c 'A-Za-z0-9' '_' | tr -s '_' | sed 's/^_*//; s/_*$//')"
        [ -n "$slug" ] || slug="site"
        slug="${slug}_$(printf '%s' "$name" | cksum | awk '{print $1}')"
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

# 列出网站表格（紧凑：编号 / 名称 / 类型 / 域名 / 端口 / 状态）
list_sites(){
    local names name n=0 type domain port status conf
    names="$(site_names)"
    if [ -z "$names" ]; then
        echo "  ${DIM}还没有网站。${RESET}"
        return 0
    fi
    echo "  ${BOLD}$(_pad '#' 3) $(_pad '名称' 16) $(_pad '类型' 6) $(_pad '域名' 26) $(_pad '端口' 6) 状态${RESET}"
    for name in $names; do
        n=$((n + 1))
        site_meta_load "$name" || continue
        domain="$S_DOMAIN"; port="$S_PORT"
        if [ "$S_TYPE" = "proxy" ]; then type="反代"; else type="静态"; fi
        conf="${VHOST_DIR}/${SITE_CONF_PREFIX}${name}.conf"
        if [ -f "$conf" ]; then
            status="${GREEN}● 启用${RESET}"
        else
            status="${YELLOW}○ 停用${RESET}"
        fi
        printf '  '
        _pad "$n" 3
        printf ' '
        _pad "$name" 16
        printf ' '
        _pad "$type" 6
        printf ' '
        _pad "$domain" 26
        printf ' '
        _pad "$port" 6
        printf ' %s\n' "$status"
    done
    return 0
}

# 列出网站并让用户选一个，结果写进 _PICKED_SITE
pick_site(){
    local names name i=0 choice k=0
    names="$(site_names)"
    if [ -z "$names" ]; then
        warn "还没有 web.sh 管理的网站"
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
        _menu_read "${1:-选择网站编号： }" || return 1
        choice="$_MENU_INPUT"
        case "$choice" in
            q|Q|0) return 1 ;;
            ''|*[!0-9]*) _bad_choice "输入网站编号"; continue ;;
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

# 新建网站：$1 = static | proxy
create_site(){
    local type="$1" name="" domain="" port="" root="" upstream="" ws="0" spa="0"
    if ! nginx_available; then
        warn "nginx 未安装，请先到主菜单 8 安装 nginx"
        return 1
    fi
    echo
    if [ "$type" = "static" ]; then
        echo "  ${BOLD}新建静态网站${RESET}"
    else
        echo "  ${BOLD}新建反向代理${RESET}"
    fi
    echo

    while :; do
        _ask "  网站名称（中文、字母、数字都可以，如 blog 或 我的博客）： " || return
        name="$(trim "${_ASK_VALUE:-}")"
        [ -n "$name" ] || { warn "名称不能为空"; continue; }
        if ! is_valid_name "$name"; then
            warn "名称只支持中文、字母、数字和 . _ -，不能有空格，最长 40 字"
            continue
        fi
        if [ -f "$SITE_META_DIR/${name}.meta" ]; then
            warn "网站 ${name} 已存在"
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
        _ask "  监听端口（直接回车 = 80；输入 r = 随机空闲端口）： " || return
        port="$(trim "${_ASK_VALUE:-}")"
        case "$port" in
            r|R|rand|random|随机)
                port="$(_random_port "$domain" "")" || { warn "找不到空闲端口，请手动输入"; continue; }
                info "已随机选择端口：${port}"
                ;;
            '') port="80" ;;
        esac
        if ! is_valid_port "$port"; then warn "端口必须是 1-65535 的数字（或输入 r 随机）"; continue; fi
        _port_check_for_site "$port" "$domain" "" || continue
        break
    done

    if [ "$type" = "static" ]; then
        while :; do
            _ask "  网站目录（直接回车 = /var/www/${name}）： " || return
            root="$(trim "${_ASK_VALUE:-}")"
            [ -n "$root" ] || root="/var/www/${name}"
            if is_valid_path "$root"; then break; fi
            warn "目录必须是以 / 开头的绝对路径，且不能含空格、分号或引号"
        done
        _ask "  单页应用（Vue/React 这类前端）？输入 y 开启，其它关闭： " || return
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
    kv "网站名称" "$name"
    if [ "$type" = "static" ]; then kv "类型" "静态网站"; else kv "类型" "反向代理"; fi
    kv "域名" "$domain"
    kv "监听端口" "$port"
    if [ "$type" = "static" ]; then
        kv "网站目录" "$root"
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
            warn "无法创建网站目录：$root"
            return 1
        fi
        if [ ! -f "$root/index.html" ]; then
            printf '<!doctype html>\n<html lang="zh-CN">\n<head>\n<meta charset="utf-8">\n<meta name="viewport" content="width=device-width, initial-scale=1">\n<title>%s</title>\n</head>\n<body>\n<h1>%s</h1>\n<p>web.sh static site</p>\n</body>\n</html>\n' "$name" "$name" > "$root/index.html" 2>/dev/null || true
        fi
    fi

    site_meta_write "$name" "$type" "$domain" "$port" "$root" "$upstream" "$ws" "$spa" || {
        warn "写网站记录失败"
        return 1
    }
    if ! write_site_conf "$name"; then
        rm -f "$SITE_META_DIR/${name}.meta" 2>/dev/null || true
        warn "生成网站配置失败"
        return 1
    fi
    if ! nginx_reload; then
        warn "nginx 加载失败，已回滚网站 ${name}"
        rm -f "$(site_conf_file "$name")" 2>/dev/null || true
        rm -f "$SITE_META_DIR/${name}.meta" 2>/dev/null || true
        nginx_reload >/dev/null 2>&1 || true
        return 1
    fi
    ok "网站 ${name} 已创建并生效"
    info "配置：$(site_conf_file "$name")"
}

edit_site(){
    local name="$1" new_domain new_port new_root new_upstream new_ws new_spa wsv
    local bak_meta bak_conf cur_conf disabled=0
    site_meta_load "$name" || return 1
    cur_conf="${VHOST_DIR}/${SITE_CONF_PREFIX}${name}.conf"
    [ -f "$SITE_DISABLED_DIR/${SITE_CONF_PREFIX}${name}.conf" ] && disabled=1
    echo
    echo "  ${BOLD}编辑网站：${name}${RESET}"
    echo "  ${DIM}直接回车 = 保持当前值${RESET}"

    _ask "  域名（当前：${S_DOMAIN}）： " || return
    new_domain="$(trim "${_ASK_VALUE:-}")"
    [ -n "$new_domain" ] || new_domain="$S_DOMAIN"
    is_valid_domain "$new_domain" || { warn "域名格式不对"; return 1; }

    while :; do
        _ask "  监听端口（当前：${S_PORT}；输入 r = 随机空闲端口）： " || return
        new_port="$(trim "${_ASK_VALUE:-}")"
        [ -n "$new_port" ] || new_port="$S_PORT"
        case "$new_port" in
            r|R|rand|random|随机)
                new_port="$(_random_port "$new_domain" "$name")" || { warn "找不到空闲端口，请手动输入"; continue; }
                info "已随机选择端口：${new_port}"
                ;;
        esac
        if ! is_valid_port "$new_port"; then warn "端口无效"; continue; fi
        [ "$new_port" = "$S_PORT" ] && break
        _port_check_for_site "$new_port" "$new_domain" "$name" || continue
        break
    done

    new_root="$S_ROOT"; new_upstream="$S_UPSTREAM"; new_ws="$S_WS"; new_spa="${S_SPA:-0}"
    if [ "$S_TYPE" = "static" ]; then
        _ask "  网站目录（当前：${S_ROOT}）： " || return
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
        warn "写网站记录失败"
        rm -f "$bak_meta" "$bak_conf" 2>/dev/null || true
        return 1
    fi

    if [ "$disabled" = "1" ]; then
        mkdir -p "$SITE_DISABLED_DIR" 2>/dev/null || true
        if site_render_conf "$name" > "$SITE_DISABLED_DIR/${SITE_CONF_PREFIX}${name}.conf"; then
            rm -f "$bak_meta" "$bak_conf" 2>/dev/null || true
            ok "网站 ${name} 已更新（当前为停用状态，启用后生效）"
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
    ok "网站 ${name} 已更新"
}

toggle_site(){
    local name="$1" conf dis
    conf="$(site_conf_file "$name")"
    dis="$SITE_DISABLED_DIR/${SITE_CONF_PREFIX}${name}.conf"
    mkdir -p "$SITE_DISABLED_DIR" 2>/dev/null || true
    if [ -f "$conf" ]; then
        mv -f "$conf" "$dis" 2>/dev/null || { warn "停用失败：无法移动配置"; return 1; }
        if nginx_reload; then
            ok "网站 ${name} 已停用"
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
            ok "网站 ${name} 已启用"
        else
            warn "重载失败，已恢复停用"
            mv -f "$conf" "$dis" 2>/dev/null || true
            nginx_reload >/dev/null 2>&1 || true
            return 1
        fi
    else
        warn "网站 ${name} 的配置文件不存在（可编辑网站重新生成）"
        return 1
    fi
}

rename_site(){
    local old="$1" new="" disabled=0 old_conf new_conf bak
    site_meta_load "$old" || return 1
    old_conf="$(site_conf_file "$old")"
    [ -f "$SITE_DISABLED_DIR/${SITE_CONF_PREFIX}${old}.conf" ] && disabled=1
    [ -f "$old_conf" ] || disabled=1
    echo
    kv "网站名称" "$old"
    while :; do
        _ask "  新名称（回车取消）： " || return 0
        new="$(trim "${_ASK_VALUE:-}")"
        [ -n "$new" ] || { info "已取消"; return 0; }
        [ "$new" = "$old" ] && { info "名称未变化"; return 0; }
        if ! is_valid_name "$new"; then
            warn "名称只支持中文、字母、数字和 . _ -，不能有空格，最长 40 字"
            continue
        fi
        [ -e "$SITE_META_DIR/${new}.meta" ] && { warn "已有同名网站：${new}"; continue; }
        break
    done
    bak="$SITE_META_DIR/.${old}.meta.bak.$$"
    cp -f "$SITE_META_DIR/${old}.meta" "$bak" 2>/dev/null || true
    if ! site_meta_write "$new" "$S_TYPE" "$S_DOMAIN" "$S_PORT" "$S_ROOT" "$S_UPSTREAM" "$S_WS" "${S_SPA:-0}"; then
        warn "改名失败"
        rm -f "$SITE_META_DIR/${new}.meta" "$bak" 2>/dev/null
        return 1
    fi
    if [ "$disabled" = "1" ]; then
        if [ -f "$SITE_DISABLED_DIR/${SITE_CONF_PREFIX}${old}.conf" ]; then
            mv -f "$SITE_DISABLED_DIR/${SITE_CONF_PREFIX}${old}.conf" "$SITE_DISABLED_DIR/${SITE_CONF_PREFIX}${new}.conf" 2>/dev/null || true
        fi
        rm -f "$SITE_META_DIR/${old}.meta" "$bak" 2>/dev/null
        ok "已改名为 ${new}"
        return 0
    fi
    new_conf="$(site_conf_file "$new")"
    if ! write_site_conf "$new"; then
        rm -f "$SITE_META_DIR/${new}.meta" 2>/dev/null
        mv -f "$bak" "$SITE_META_DIR/${old}.meta" 2>/dev/null || true
        warn "改名失败，已恢复原名"
        return 1
    fi
    rm -f "$old_conf" 2>/dev/null || true
    if ! nginx_reload; then
        rm -f "$new_conf" 2>/dev/null || true
        mv -f "$bak" "$SITE_META_DIR/${old}.meta" 2>/dev/null || true
        rm -f "$SITE_META_DIR/${new}.meta" 2>/dev/null
        write_site_conf "$old" >/dev/null 2>&1 || true
        nginx_reload >/dev/null 2>&1 || true
        warn "改名失败，已恢复原名"
        return 1
    fi
    rm -f "$SITE_META_DIR/${old}.meta" "$bak" 2>/dev/null
    ok "已改名为 ${new}"
    return 0
}

_safe_delete_root(){
    local d="$1" self="${2:-}" n root
    case "$d" in
        ""|/|/var|/var/www|/var/www/html|/srv|/usr|/usr/share|/usr/share/nginx|/usr/share/nginx/html|/etc|/home|/root|/opt|/bin|/boot|/dev|/proc|/sys|/run|/tmp|/lib|/lib64) return 1 ;;
    esac
    case "$d" in
        /*/*) ;;
        *) return 1 ;;
    esac
    case "$d" in
        *[[:space:]]*|*[!A-Za-z0-9._/@+~-]*|*/../*|*/..|*/./*|*/.) return 1 ;;
    esac
    [ -L "$d" ] && return 1
    [ "${3:-}" = "purge" ] && return 0
    for n in $(site_names); do
        [ "$n" = "$self" ] && continue
        site_meta_load "$n" || continue
        root="$S_ROOT"
        [ -n "$root" ] || continue
        case "$root" in
            "$d"|"$d"/*) return 1 ;;
        esac
    done
    return 0
}

delete_site(){
    local name="$1" conf dis stype="" sroot=""
    site_meta_load "$name" || return 1
    stype="$S_TYPE"; sroot="$S_ROOT"
    conf="$(site_conf_file "$name")"
    dis="$SITE_DISABLED_DIR/${SITE_CONF_PREFIX}${name}.conf"
    echo
    kv "网站名称" "$name"
    if [ "$stype" = "static" ]; then kv "类型" "静态网站"; else kv "类型" "反向代理"; fi
    kv "域名" "$S_DOMAIN"
    kv "监听端口" "$S_PORT"
    if [ "$stype" = "static" ]; then
        kv "网站目录" "$sroot"
    else
        kv "后端地址" "$S_UPSTREAM"
    fi
    echo
    _ask "确认删除网站 ${name}？输入 y 确认，其它取消： " || { info "已取消"; return; }
    case "$(trim "${_ASK_VALUE:-}")" in
        y|Y) ;;
        *) info "已取消"; return ;;
    esac
    rm -f "$conf" "$dis" 2>/dev/null || true
    rm -f "$SITE_META_DIR/${name}.meta" 2>/dev/null || true
    nginx_reload >/dev/null 2>&1 || true
    ok "网站 ${name} 已删除"
    if [ "$stype" = "static" ] && [ -n "$sroot" ] && [ -d "$sroot" ]; then
        _ask "同时删除网站目录 ${sroot}？输入 y 删除，其它保留： " || { info "已保留目录 ${sroot}"; return 0; }
        case "$(trim "${_ASK_VALUE:-}")" in
            y|Y)
                if _safe_delete_root "$sroot" "$name"; then
                    if rm -rf -- "$sroot" 2>/dev/null; then
                        ok "已删除目录 ${sroot}"
                    else
                        warn "删除目录失败：${sroot}"
                    fi
                else
                    warn "该目录受保护（系统目录、符号链接，或包含其它网站），请手动处理：${sroot}"
                fi ;;
            *) info "已保留目录 ${sroot}" ;;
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

_http_fetch_quick(){
    local url="$1" out="$2"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --connect-timeout 5 --max-time 25 -o "$out" "$url" >/dev/null 2>&1
    elif command -v wget >/dev/null 2>&1; then
        wget -q -T 8 -t 1 -O "$out" "$url" >/dev/null 2>&1
    else
        return 127
    fi
}

_fetch_update_script(){
    local url="$1" out="$2" base="" user="" repo="" branch="" rest="" alt=""
    _http_fetch_quick "$url" "$out" && [ -s "$out" ] && return 0
    case "$url" in
        https://raw.githubusercontent.com/*)
            base="${url#https://raw.githubusercontent.com/}"
            user="${base%%/*}"; base="${base#*/}"
            repo="${base%%/*}"; base="${base#*/}"
            branch="${base%%/*}"; rest="${base#*/}"
            alt="https://cdn.jsdelivr.net/gh/${user}/${repo}@${branch}/${rest}"
            _http_fetch_quick "$alt" "$out" && [ -s "$out" ] && return 0
            ;;
    esac
    return 1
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
    local sname="${1:-}" dest="" url="" tmp="" arc="" unpack="" entries="" top="" clean="0"
    local nfiles="" nsize="" has_index=0 rc=0 _it=""
    if ! nginx_available; then
        warn "nginx 未安装，请先到主菜单 8 安装 nginx"
        return 1
    fi
    echo
    if [ -z "$sname" ]; then
        pick_site "选择要部署到的静态网站编号： " || return 0
        sname="$_PICKED_SITE"
    fi
    site_meta_load "$sname" || { warn "读取网站记录失败"; return 1; }
    if [ "$S_TYPE" != "static" ]; then
        warn "网站 ${sname} 不是静态网站（类型：${S_TYPE}），只能部署到静态网站"
        return 0
    fi
    dest="$S_ROOT"
    if [ -z "$dest" ]; then
        warn "网站 ${sname} 没有记录网站目录"
        return 1
    fi
    case "$dest" in
        /|/etc|/etc/*|/usr|/usr/bin|/usr/sbin|/bin|/sbin|/boot|/dev|/proc|/sys|/root|/var|/srv)
            warn "拒绝部署到系统目录：$dest"
            return 1 ;;
    esac
    echo
    kv "目标网站" "$sname"
    kv "域名" "$S_DOMAIN"
    kv "网站目录" "$dest"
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
    _ask "  是否清空现有网站目录 ${dest} 后再部署？输入 y 清空，其它合并覆盖： " || { rm -rf -- "$tmp" 2>/dev/null || true; return 0; }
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
                warn "非标准网站目录，为安全只做合并覆盖（不清空）" ;;
        esac
    fi
    # 9) 部署
    mkdir -p "$dest" 2>/dev/null || { warn "无法创建网站目录：$dest"; rm -rf -- "$tmp" 2>/dev/null || true; return 1; }
    if ! cp -a "$unpack"/. "$dest"/ 2>/dev/null; then
        warn "复制文件到网站目录失败：$dest"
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
    info "网站地址：http://${S_DOMAIN}:${S_PORT}  （静态文件立即生效，无需重载 nginx）"
    return 0
}

# ---------- 网站备份 ----------
list_backups(){
    local name="$1" off="${2:-0}" f i=0 sz
    _BK_LIST=()
    [ -d "$BACKUP_DIR/$name" ] || return 0
    for f in "$BACKUP_DIR/$name"/*.tar.gz; do
        [ -f "$f" ] || continue
        _BK_LIST+=("$f")
        i=$((i + 1))
        sz="$(du -h "$f" 2>/dev/null | awk '{print $1}')"
        printf '  %s%s)%s  %s%-34s%s %s%s%s\n' "$DIM" "$((i + off))" "$RESET" "$BOLD" "${f##*/}" "$RESET" "$DIM" "${sz:-?}" "$RESET"
    done
}

do_backup(){
    local name="$1" dir tmp out files fname
    site_meta_load "$name" || { warn "网站记录不存在"; return 1; }
    if [ "$S_TYPE" != "static" ]; then
        warn "只有静态网站可以备份"
        return 1
    fi
    if [ ! -d "$S_ROOT" ]; then
        warn "网站目录不存在：$S_ROOT"
        return 1
    fi
    dir="$BACKUP_DIR/$name"
    mkdir -p "$dir" 2>/dev/null || { warn "无法创建备份目录：$dir"; return 1; }
    tmp="$(mktemp -d 2>/dev/null || mktemp -d -t webbackup)" || { warn "无法创建临时目录"; return 1; }
    if ! cp -a "$S_ROOT" "$tmp/site" 2>/dev/null; then
        warn "复制网站文件失败"
        rm -rf -- "$tmp" 2>/dev/null || true
        return 1
    fi
    files=(site)
    [ -f "$SITE_META_DIR/${name}.meta" ] && { cp "$SITE_META_DIR/${name}.meta" "$tmp/web.meta" 2>/dev/null && files+=(web.meta); }
    if [ -f "$(site_conf_file "$name")" ]; then
        cp "$(site_conf_file "$name")" "$tmp/web.conf" 2>/dev/null && files+=(web.conf)
    fi
    fname="$(date '+%Y%m%d-%H%M%S').tar.gz"
    out="$dir/$fname"
    if ! tar -czf "$out" -C "$tmp" "${files[@]}" 2>/dev/null; then
        warn "打包失败"
        rm -f "$out" 2>/dev/null || true
        rm -rf -- "$tmp" 2>/dev/null || true
        return 1
    fi
    rm -rf -- "$tmp" 2>/dev/null || true
    if [ ! -s "$out" ]; then
        warn "打包失败"
        rm -f "$out" 2>/dev/null || true
        return 1
    fi
    ok "已备份：$out  ${DIM}($(du -h "$out" 2>/dev/null | awk '{print $1}'))${RESET}"
    return 0
}

restore_backup(){
    local name="$1" file="$2" root tmp old
    site_meta_load "$name" || { warn "网站记录不存在"; return 1; }
    if [ "$S_TYPE" != "static" ]; then
        warn "只有静态网站可以恢复备份"
        return 1
    fi
    [ -f "$file" ] || { warn "备份文件不存在"; return 1; }
    root="$S_ROOT"
    tmp="$(mktemp -d 2>/dev/null || mktemp -d -t webbackup)" || { warn "无法创建临时目录"; return 1; }
    if ! tar -xzf "$file" -C "$tmp" 2>/dev/null || [ ! -d "$tmp/site" ]; then
        warn "解压备份失败或备份内容不完整"
        rm -rf -- "$tmp" 2>/dev/null || true
        return 1
    fi
    old="${root}.old.$$"
    mkdir -p "$(dirname "$root")" 2>/dev/null || true
    if [ -d "$root" ]; then
        mv "$root" "$old" 2>/dev/null || { warn "无法移走当前目录：$root"; rm -rf -- "$tmp" 2>/dev/null || true; return 1; }
    fi
    if ! mv "$tmp/site" "$root" 2>/dev/null; then
        warn "恢复失败，已还原为恢复前的目录"
        [ -d "$old" ] && mv "$old" "$root" 2>/dev/null || true
        rm -rf -- "$tmp" 2>/dev/null || true
        return 1
    fi
    rm -rf -- "$old" 2>/dev/null || true
    rm -rf -- "$tmp" 2>/dev/null || true
    ok "已恢复网站文件到 ${root}"
    return 0
}

download_backup(){
    local file="$1" dir base ip srv="" kind="" tdir="" ngx=""
    [ -f "$file" ] || { warn "备份文件不存在"; return 1; }
    dir="$(dirname "$file")"
    base="$(basename "$file")"
    _DL_PORT="$(_random_port "" "")"
    _DL_FILE="$base"
    [ -n "$_DL_PORT" ] || { warn "没有可用端口"; return 1; }
    if command -v python3 >/dev/null 2>&1; then
        ( cd "$dir" && exec python3 -m http.server "$_DL_PORT" --bind 0.0.0.0 ) >/dev/null 2>&1 &
        srv=$!; kind=python
    elif command -v python >/dev/null 2>&1 && python -c 'import http.server' >/dev/null 2>&1; then
        ( cd "$dir" && exec python -m http.server "$_DL_PORT" --bind 0.0.0.0 ) >/dev/null 2>&1 &
        srv=$!; kind=python
    fi
    if [ -z "$srv" ]; then
        ngx="$(nginx_bin_path 2>/dev/null || true)"
        if [ -n "$ngx" ] && [ -x "$ngx" ]; then
            tdir="$(mktemp -d 2>/dev/null || mktemp -d -t webdl)" || tdir=""
            if [ -n "$tdir" ]; then
                cat > "$tdir/dl.conf" <<EOF
user root;
worker_processes 1;
daemon off;
pid $tdir/nginx.pid;
error_log $tdir/error.log warn;
events { worker_connections 64; }
http {
    default_type application/octet-stream;
    access_log off;
    client_body_temp_path $tdir/body;
    proxy_temp_path $tdir/proxy;
    fastcgi_temp_path $tdir/fastcgi;
    uwsgi_temp_path $tdir/uwsgi;
    scgi_temp_path $tdir/scgi;
    server {
        listen $_DL_PORT;
        root "$dir";
    }
}
EOF
                "$ngx" -p "$tdir" -c "$tdir/dl.conf" >/dev/null 2>&1 &
                srv=$!; kind=nginx
            fi
        fi
    fi
    if [ -z "$srv" ] && command -v busybox >/dev/null 2>&1 && busybox --list 2>/dev/null | grep -qx httpd; then
        busybox httpd -f -p "$_DL_PORT" -h "$dir" >/dev/null 2>&1 &
        srv=$!; kind=busybox
    fi
    if [ -z "$srv" ] && command -v php >/dev/null 2>&1; then
        ( cd "$dir" && exec php -S "0.0.0.0:$_DL_PORT" -t "$dir" ) >/dev/null 2>&1 &
        srv=$!; kind=php
    fi
    if [ -z "$srv" ]; then
        [ -n "$tdir" ] && rm -rf -- "$tdir" 2>/dev/null || true
        warn "缺少 python3 / nginx / busybox / php，无法开启下载服务"
        info "备份文件：$file"
        info "可手动下载：scp root@<服务器IP>:${file} ."
        return 1
    fi
    sleep 0.6
    if [ "$kind" = "nginx" ]; then
        if ! kill -0 "$srv" 2>/dev/null || ! _port_listening "$_DL_PORT"; then
            kill "$srv" 2>/dev/null || true
            [ -n "$tdir" ] && [ -f "$tdir/error.log" ] && warn "nginx 下载服务启动失败：$(tail -n 1 "$tdir/error.log" 2>/dev/null)"
            [ -n "$tdir" ] && rm -rf -- "$tdir" 2>/dev/null || true
            warn "下载服务启动失败"
            return 1
        fi
    elif ! _port_listening "$_DL_PORT"; then
        kill "$srv" 2>/dev/null || true
        [ -n "$tdir" ] && rm -rf -- "$tdir" 2>/dev/null || true
        warn "下载服务启动失败"
        return 1
    fi
    ip="$(_local_ip)"
    [ -n "$ip" ] || ip="127.0.0.1"
    _clear
    panel "下载备份"
    kv "文件" "$base"
    kv "大小" "$(du -h "$file" 2>/dev/null | awk '{print $1}')"
    kv "地址" "${BOLD}http://${ip}:${_DL_PORT}/${base}${RESET}"
    echo
    echo "  ${DIM}浏览器打开上面的地址下载；打不开就把 IP 换成服务器公网 IP${RESET}"
    echo
    _ask "下载完成后按回车停止服务： " || true
    kill "$srv" 2>/dev/null || true
    wait "$srv" 2>/dev/null || true
    [ -n "$tdir" ] && rm -rf -- "$tdir" 2>/dev/null || true
    ok "下载服务已停止"
    return 0
}

backup_action(){
    local name="$1" file="$2"
    while :; do
        _clear
        panel "备份 · ${file##*/}"
        kv "网站" "$name"
        kv "大小" "$(du -h "$file" 2>/dev/null | awk '{print $1}')"
        kv "位置" "$file"
        echo
        mi 1 "下载到电脑" "开临时地址，用浏览器保存"
        mi 2 "恢复备份" "用这个备份覆盖网站文件"
        mi 3 "删除备份" "只删这个备份文件" "$RED"
        mi_back
        _menu_read "请选择： " || return 0
        case "$_MENU_INPUT" in
            1) download_backup "$file"; pause ;;
            2)
                echo
                _ask "用这个备份覆盖网站 ${name} 的文件？输入 y 确认： " || return 0
                case "$(trim "${_ASK_VALUE:-}")" in
                    y|Y) restore_backup "$name" "$file" || true ;;
                    *) info "已取消" ;;
                esac
                pause ;;
            3)
                echo
                _ask "删除备份 ${file##*/}？输入 y 确认： " || return 0
                case "$(trim "${_ASK_VALUE:-}")" in
                    y|Y) rm -f "$file" 2>/dev/null && ok "已删除备份" || warn "删除失败" ;;
                    *) info "已取消" ;;
                esac
                pause
                return 0 ;;
            0|q|Q) return 0 ;;
            *) _bad_choice "输入 0-3" ;;
        esac
    done
}

backup_menu(){
    local name="$1" idx cnt max
    while :; do
        _clear
        panel "备份 · ${name}"
        echo
        mi 1 "备份网站" "把网站文件和配置打包保存"
        list_backups "$name" 1
        cnt="${#_BK_LIST[@]}"
        max=$((cnt + 1))
        if [ "$cnt" = "0" ]; then
            echo "  ${DIM}还没有备份${RESET}"
        fi
        mi_back
        _menu_read "请选择： " || return 0
        case "$_MENU_INPUT" in
            1)
                echo
                do_backup "$name" || true
                pause ;;
            q|Q|0) return 0 ;;
            *[!0-9]*) _bad_choice "输入 0-${max}" ;;
            *)
                idx="$_MENU_INPUT"
                if [ "$cnt" -gt 0 ] && [ "$idx" -ge 2 ] && [ "$idx" -le "$max" ]; then
                    backup_action "$name" "${_BK_LIST[$((idx - 2))]}"
                else
                    _bad_choice "编号超出范围（0-${max}）"
                fi ;;
        esac
    done
}

backup_site_entry(){
    local s
    if ! nginx_available; then
        warn "nginx 未安装"
        info "请先到主菜单 8 安装 / 卸载 nginx"
        return 0
    fi
    if [ -z "$(site_names)" ]; then
        info "还没有网站，先到主菜单 2 新建静态网站"
        return 0
    fi
    pick_site "选择要备份的网站编号： " || return 0
    s="$_PICKED_SITE"
    site_meta_load "$s" || { warn "网站记录不存在：$s"; return 1; }
    if [ "$S_TYPE" != "static" ]; then
        warn "只有静态网站可以备份（${s} 是反向代理）"
        return 0
    fi
    backup_menu "$s"
}

# ---------- 端口 / 状态 / 日志 ----------
# 启用中的网站用到的端口（空格分隔，去重排序）
_site_ports(){
    local s
    for s in $(site_names); do
        [ -f "${VHOST_DIR}/${SITE_CONF_PREFIX}${s}.conf" ] || continue
        ( site_meta_load "$s" >/dev/null 2>&1 && [ -n "${S_PORT:-}" ] && printf '%s\n' "$S_PORT" ) || true
    done | sort -n -u | tr '\n' ' '
}

_listening_ports(){
    local out="" p hl="" res=""
    if command -v ss >/dev/null 2>&1; then
        out="$(ss -ltn 2>/dev/null | awk 'NR>1 { n=split($4,a,":"); print a[n] }' | sort -n -u | tr '\n' ' ')"
    fi
    if [ -z "$out" ]; then
        out="$(awk 'NR>1 && $4=="0A" { n=split($2,a,":"); print a[n] }' /proc/net/tcp /proc/net/tcp6 2>/dev/null | while read -r h; do [ -n "$h" ] && printf '%d\n' "0x$h" 2>/dev/null || true; done | sort -n -u | tr '\n' ' ')"
    fi
    out="${out% }"
    [ -n "$out" ] || { printf '（无）'; return 0; }
    hl=" $(_site_ports) "
    for p in $out; do
        case "$hl" in
            *" $p "*) res="$res ${BOLD}${GREEN}${p}${RESET}" ;;
            *) res="$res $p" ;;
        esac
    done
    printf '%s' "${res# }"
}

# nginx 进程占用：内存（所有 nginx 进程 RSS 之和）+ CPU（0.5 秒瞬时采样）
_nginx_res(){
    local d p comm rss pids="" total=0 t t1=0 t2=0 hz=100 dlt=0 cpu memtxt=""
    for d in /proc/[0-9]*; do
        [ -r "$d/comm" ] || continue
        IFS= read -r comm < "$d/comm" 2>/dev/null || continue
        case "$comm" in nginx|nginx:*) ;; *) continue ;; esac
        rss="$(awk '/^VmRSS:/{print $2}' "$d/status" 2>/dev/null)"
        case "$rss" in ''|*[!0-9]*) rss=0 ;; esac
        total=$((total + rss))
        pids="$pids ${d#/proc/}"
    done
    [ -n "$pids" ] || return 1
    hz="$(getconf CLK_TCK 2>/dev/null || echo 100)"
    case "$hz" in ''|*[!0-9]*|0) hz=100 ;; esac
    for p in $pids; do
        t="$(awk '{ i=index($0,")"); s=substr($0,i+2); split(s,a," "); print a[12]+a[13] }' "/proc/$p/stat" 2>/dev/null)"
        case "$t" in ''|*[!0-9]*) t=0 ;; esac
        t1=$((t1 + t))
    done
    sleep 0.5
    for p in $pids; do
        t="$(awk '{ i=index($0,")"); s=substr($0,i+2); split(s,a," "); print a[12]+a[13] }' "/proc/$p/stat" 2>/dev/null)"
        case "$t" in ''|*[!0-9]*) t=0 ;; esac
        t2=$((t2 + t))
    done
    dlt=$((t2 - t1)); [ "$dlt" -lt 0 ] && dlt=0
    cpu="$(awk -v d="$dlt" -v hz="$hz" 'BEGIN{ printf "%.0f", d*100/(hz*0.5) }')"
    [ "$total" -gt 0 ] && memtxt="$(awk -v k="$total" 'BEGIN{ if (k>=1024) printf "%.1f MB", k/1024; else printf "%d KB", k }')"
    printf '内存 %s · CPU %s%%' "${memtxt:-0 KB}" "$cpu"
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
            local res
            res="$(_nginx_res 2>/dev/null || true)"
            [ -n "$res" ] && kv "资源占用" "$res"
        else
            kv "运行状态" "$(status_dot 0) ${RED}未运行${RESET}"
        fi
        kv "网站目录" "${VHOST_DIR:-未探测到}"
        _site_counts
        kv "web.sh 网站" "${SITE_TOTAL} 个  ${DIM}(启用 ${SITE_ENABLED} / 停用 ${SITE_DISABLED})${RESET}"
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
uninstall_nginx(){
    local mode="${1:-purge}" n r dup roots=() purge_roots=0
    if ! nginx_available; then
        info "本机未安装 nginx，无需卸载"
        return 0
    fi
    if [ "$mode" = "purge" ]; then
        for n in $(site_names); do
            site_meta_load "$n" || continue
            [ "$S_TYPE" = "static" ] || continue
            [ -n "$S_ROOT" ] && [ -d "$S_ROOT" ] || continue
            dup=0
            for r in "${roots[@]}"; do
                if [ "$r" = "$S_ROOT" ]; then dup=1; break; fi
            done
            [ "$dup" = "1" ] || roots+=("$S_ROOT")
        done
        echo
        warn "卸载 nginx 会移除整个 nginx（含你自己在 /etc/nginx 下配置的其它网站）"
        info "同时会删除 web.sh 管理的全部网站配置与记录（${WEB_ETC}）"
    else
        echo
        warn "卸载 nginx 会移除整个 nginx（含你自己在 /etc/nginx 下配置的其它网站）"
        info "同时会删除 web.sh 管理的全部网站配置与记录（${WEB_ETC}），网站文件保留"
    fi
    echo
    _ask "输入 DELETE 确认卸载，其它取消： " || { info "已取消"; return 0; }
    if [ "$(trim "${_ASK_VALUE:-}")" != "DELETE" ]; then
        info "已取消"
        return 0
    fi
    if [ "$mode" = "purge" ] && [ "${#roots[@]}" -gt 0 ]; then
        echo
        info "检测到以下网站文件目录："
        for r in "${roots[@]}"; do
            echo "    ${r}"
        done
        echo
        if _ask "同时删除以上目录？输入 y 删除，其它保留： "; then
            case "$(trim "${_ASK_VALUE:-}")" in
                y|Y) purge_roots=1 ;;
            esac
        fi
        [ "$purge_roots" = "1" ] || info "网站文件目录将保留"
    fi
    info "正在卸载 nginx，请稍候…"
    case "$INIT" in
        systemd)
            timeout 15 systemctl stop nginx >/dev/null 2>&1 || true
            timeout 15 systemctl disable nginx >/dev/null 2>&1 || true ;;
        openrc)
            timeout 15 "$RC_SERVICE" nginx stop >/dev/null 2>&1 || true
            timeout 15 "$RC_UPDATE" del nginx default >/dev/null 2>&1 || true ;;
        sysv)
            [ -x /etc/init.d/nginx ] && timeout 15 /etc/init.d/nginx stop >/dev/null 2>&1 || true ;;
    esac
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
    if [ "$purge_roots" = "1" ]; then
        for r in "${roots[@]}"; do
            [ -d "$r" ] || continue
            if _safe_delete_root "$r" "" purge; then
                if rm -rf -- "$r" 2>/dev/null; then
                    ok "已删除目录 ${r}"
                else
                    warn "删除目录失败：${r}"
                fi
            else
                warn "目录受保护，已跳过：${r}"
            fi
        done
    fi
    detect_nginx_dir
    return 0
}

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
        mi 1 "安装 nginx" "按当前系统自动安装"
        mi 2 "卸载 nginx" "删除 nginx 和所有网站配置" "$RED"
        mi 3 "卸载 nginx" "删除 nginx，仅保留网站文件" "$RED"
        mi_back
        _menu_read "请选择： " || return
        case "$_MENU_INPUT" in
            1)
                if nginx_available; then
                    info "nginx 已安装：$(nginx_version)"
                    pause
                    continue
                fi
                info "正在安装 nginx…"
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
            2) uninstall_nginx purge; pause ;;
            3) uninstall_nginx files; pause ;;
            q|Q|0) return ;;
            *) _bad_choice "输入 0-3" ;;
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
            info "请先到主菜单 8 安装 / 卸载 nginx"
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
            local res
            res="$(_nginx_res 2>/dev/null || true)"
            [ -n "$res" ] && kv "资源占用" "$res"
        else
            kv "运行状态" "$(status_dot 0) ${RED}未运行${RESET}"
        fi
        kv "服务管理" "$(_init_label)"
        kv "nginx 版本" "$(nginx_version)"
        echo
        hr
        mi2 1 "启动 nginx" 2 "停止 nginx"
        mi2 3 "重启 nginx" 4 "重载配置"
        mi2 5 "检查配置"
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
        panel "网站管理"
        if ! nginx_available; then
            warn "nginx 未安装"
            info "请先到主菜单 8 安装 / 卸载 nginx"
            pause
            return
        fi
        _site_counts
        if [ "$SITE_TOTAL" = "0" ]; then
            echo "  ${DIM}还没有网站。回到主菜单选 2 新建静态网站，或选 3 新建反向代理。${RESET}"
            echo
            pause
            return
        fi
        list_sites
        echo
        hr
        echo "  输入网站编号进入管理（编辑 / 启停 / 端口 / 配置 / 改名 / 删除）"
        mi_back
        echo
        _menu_read "请输入网站编号： " || return
        case "$_MENU_INPUT" in
            0|q|Q) return ;;
            ''|*[!0-9]*) _bad_choice "请输入网站编号（1-${SITE_TOTAL}）" ;;
            *)
                if _site_at "$_MENU_INPUT"; then
                    site_manage "$_PICKED_SITE"
                else
                    _bad_choice "请输入 1-${SITE_TOTAL} 之间的编号"
                fi ;;
        esac
    done
}

site_manage(){
    local name="${1:-}"
    [ -n "$name" ] || return 0
    while :; do
        _clear
        site_meta_load "$name" || { warn "网站记录不存在：${name}"; return 1; }
        panel "网站 · ${name}"
        if [ "$S_TYPE" = "static" ]; then kv "类型" "静态网站"; else kv "类型" "反向代理"; fi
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
            kv "状态" "${GREEN}● 启用${RESET}"
        else
            kv "状态" "${YELLOW}○ 停用${RESET}"
        fi
        echo
        hr
        mi2 1 "编辑网站" 2 "启用 / 停用"
        mi2 3 "改端口" 4 "查看配置"
        if [ "$S_TYPE" = "static" ]; then
            mi2 5 "重命名" 6 "远程上传"
            mi2 7 "备份" 8 "删除网站"
        else
            mi2 5 "重命名" 6 "删除网站"
        fi
        mi_back
        _menu_read "请选择： " || return 0
        case "$_MENU_INPUT" in
            1) edit_site "$name"; pause ;;
            2) toggle_site "$name"; pause ;;
            3) change_site_port "$name"; pause ;;
            4)
                _clear
                panel "网站配置 · ${name}"
                if [ -f "$VHOST_DIR/${SITE_CONF_PREFIX}${name}.conf" ]; then
                    cat "$VHOST_DIR/${SITE_CONF_PREFIX}${name}.conf"
                elif [ -f "$SITE_DISABLED_DIR/${SITE_CONF_PREFIX}${name}.conf" ]; then
                    echo "  ${DIM}（网站已停用，以下为暂存的配置）${RESET}"
                    echo
                    cat "$SITE_DISABLED_DIR/${SITE_CONF_PREFIX}${name}.conf"
                else
                    warn "配置文件不存在：${VHOST_DIR}/${SITE_CONF_PREFIX}${name}.conf"
                fi
                echo
                pause ;;
            5) rename_site "$name"; pause; return 0 ;;
            6)
                if [ "$S_TYPE" = "static" ]; then
                    deploy_remote "$name"
                    pause
                else
                    delete_site "$name"
                    pause
                    return 0
                fi ;;
            7)
                if [ "$S_TYPE" = "static" ]; then
                    backup_menu "$name"
                else
                    _bad_choice "输入 0-6"
                fi ;;
            8)
                if [ "$S_TYPE" = "static" ]; then
                    delete_site "$name"
                    pause
                    return 0
                fi
                _bad_choice "输入 0-6" ;;
            0|q|Q) return 0 ;;
            *) if [ "$S_TYPE" = "static" ]; then _bad_choice "输入 0-8"; else _bad_choice "输入 0-6"; fi ;;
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
    if ! _fetch_update_script "$url" "$tmp/web.sh"; then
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
    real="$0"
    case "$real" in
        */*) ;;
        *) command -v -- "$real" >/dev/null 2>&1 && real="$(command -v -- "$real")" ;;
    esac
    if [ -z "$real" ] || [ ! -f "$real" ]; then
        warn "无法定位当前脚本文件（可能通过管道运行）"
        info "请先下载到文件再运行：curl -fsSL -o web.sh ${url} && bash web.sh"
        rm -rf -- "$tmp" 2>/dev/null || true
        return 1
    fi
    if command -v readlink >/dev/null 2>&1; then
        real="$(readlink -f -- "$real" 2>/dev/null || printf '%s' "$real")"
    fi
    real="$(cd "$(dirname "$real")" 2>/dev/null && pwd)/$(basename "$real")"
    base="$(basename "$real")"
    cp -f "$real" "${real}.bak" 2>/dev/null || true
    if ! cp -f "$tmp/web.sh" "${real}.new.$$" 2>/dev/null; then
        warn "写入失败，原脚本未改动（备份在 ${real}.bak）"
        rm -f "${real}.new.$$" 2>/dev/null
        rm -rf -- "$tmp" 2>/dev/null || true
        return 1
    fi
    chmod +x "${real}.new.$$" 2>/dev/null || true
    if ! mv -f "${real}.new.$$" "$real" 2>/dev/null; then
        warn "替换脚本失败，原脚本未改动"
        rm -f "${real}.new.$$" 2>/dev/null
        rm -rf -- "$tmp" 2>/dev/null || true
        return 1
    fi
    ensure_web_cmd
    rm -rf -- "$tmp" 2>/dev/null || true
    ok "已更新到 $remote（旧版备份在 ${real}.bak）"
    run="$real"
    if [ "${WEB_FROM_PIPE:-0}" = "1" ]; then
        wb="${WEB_BIN:-/usr/local/bin/web}"
        if [ -f "$wb" ] && grep -q "^VERSION=\"${remote}\"" "$wb" 2>/dev/null; then
            run="$wb"
        fi
    fi
    if [ -t 0 ] && [ -t 1 ] && [ -f "$run" ]; then
        info "正在打开新版 ${remote}…"
        exec bash "$run"
    fi
    info "重新运行 ${base} 即可使用新版"
    return 0
}

# ---------- 端口管理 ----------
show_site_ports(){
    local names name n=0 st owner
    names="$(site_names)"
    if [ -z "$names" ]; then
        echo "  ${DIM}还没有网站${RESET}"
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

# 修改指定网站端口：备份 → 写 meta → 重渲染 conf → 校验/重载 → 失败回滚
change_site_port(){
    local name="$1" cur_port="" new_port="" bak_meta="" bak_conf="" cur_conf="" disabled=0
    site_meta_load "$name" || return 1
    cur_port="$S_PORT"
    cur_conf="${VHOST_DIR}/${SITE_CONF_PREFIX}${name}.conf"
    [ -f "$SITE_DISABLED_DIR/${SITE_CONF_PREFIX}${name}.conf" ] && disabled=1
    echo
    kv "网站" "$name"
    kv "当前端口" "$cur_port"
    kv "域名" "$S_DOMAIN"
    while :; do
        _ask "  新的监听端口（直接回车取消；输入 r = 随机空闲端口）： " || return 0
        new_port="$(trim "${_ASK_VALUE:-}")"
        [ -n "$new_port" ] || { info "已取消"; return 0; }
        case "$new_port" in
            r|R|rand|random|随机)
                new_port="$(_random_port "$S_DOMAIN" "$name")" || { warn "找不到空闲端口，请手动输入"; continue; }
                info "已随机选择端口：${new_port}"
                ;;
        esac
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
        warn "写网站记录失败"
        rm -f "$bak_meta" "$bak_conf" 2>/dev/null || true
        return 1
    fi

    if [ "$disabled" = "1" ]; then
        mkdir -p "$SITE_DISABLED_DIR" 2>/dev/null || true
        if site_render_conf "$name" > "$SITE_DISABLED_DIR/${SITE_CONF_PREFIX}${name}.conf"; then
            rm -f "$bak_meta" "$bak_conf" 2>/dev/null || true
            ok "网站 ${name} 端口已改为 ${new_port}（当前为停用状态，启用后生效）"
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
    ok "网站 ${name} 端口已改为 ${new_port}（记得在防火墙 / 安全组放行该端口）"
    return 0
}

check_port_conflicts(){
    local names name c="" owner="" conflicts=0 other=0
    names="$(site_names)"
    echo
    echo "  ${BOLD}端口冲突检查${RESET}"
    if [ -z "$names" ]; then
        echo "  ${DIM}还没有网站${RESET}"
        return 0
    fi
    for name in $names; do
        site_meta_load "$name" || continue
        c="$(_site_port_conflict "$S_PORT" "$S_DOMAIN" "$name" 2>/dev/null || true)"
        if [ -n "$c" ]; then
            # 同一对冲突只报一次（按名称取较小者输出）
            if [ "$(printf '%s\n%s\n' "$name" "$c" | sort | head -n1)" = "$name" ]; then
                warn "网站 ${name} 与 ${c} 端口相同（${S_PORT}）且域名重叠，nginx 只会命中先加载的那个"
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
                *) warn "网站 ${name} 端口 ${S_PORT} 被其它进程占用：${owner}"
                   other=$((other + 1)) ;;
            esac
        fi
    done
    if [ "$conflicts" = "0" ] && [ "$other" = "0" ]; then
        ok "未发现端口冲突（网站间无同端口域名重叠，端口未被非 nginx 进程占用）"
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
        mi2 1 "改网站端口" 2 "检查端口冲突"
        mi2 3 "查看系统端口"
        mi_back
        _menu_read "请输入编号： " || return
        case "$_MENU_INPUT" in
            1)
                if pick_site "选择要修改端口的网站编号： "; then
                    change_site_port "$_PICKED_SITE"
                    pause
                fi ;;
            2)
                _clear
                panel "端口冲突检查"
                check_port_conflicts
                echo
                pause ;;
            3)
                _clear
                panel "系统监听端口"
                echo "  $(_listening_ports)"
                echo
                pause ;;
            q|Q|0) return ;;
            *) _bad_choice "请输入 0-3 之间的编号" ;;
        esac
    done
}

status_menu(){
    while :; do
        _clear
        panel "状态与日志"
        show_overview
        echo
        mi 1 "错误日志" "最近 40 行，网站打不开先看这个"
        mi 2 "访问日志" "最近 40 行，谁访问过"
        mi_back
        _menu_read "请输入编号： " || return
        case "$_MENU_INPUT" in
            1) show_log error_log ;;
            2) show_log access_log ;;
            q|Q|0) return ;;
            *) _bad_choice "请输入 1 或 2" ;;
        esac
    done
}

menu(){
    need_root
    while :; do
        _clear
        local env_tag="" ip="" pid="" res=""
        [ "$IS_CONTAINER" = "1" ] && env_tag=" · 容器"
        panel "nginx 管理面板"
        kv "系统" "${OS}${VER:+ ${VER}}${env_tag} · $(_init_label)"
        if nginx_available; then
            pid="$(nginx_pid)"
            if nginx_running; then
                kv "nginx" "$(status_dot 1) ${GREEN}运行中${RESET}  ${DIM}$(nginx_version)${pid:+ · PID $pid}${RESET}"
                res="$(_nginx_res 2>/dev/null || true)"
                [ -n "$res" ] && kv "资源" "$res"
            else
                kv "nginx" "$(status_dot 0) ${RED}未运行${RESET}  ${DIM}$(nginx_version)${RESET}"
            fi
            _site_counts
            kv "网站" "${SITE_TOTAL} 个  ${DIM}(启用 ${SITE_ENABLED} · 停用 ${SITE_DISABLED})${RESET}"
            kv "监听" "$(_listening_ports)"
        else
            kv "nginx" "${YELLOW}未安装${RESET}  ${DIM}选 8 安装${RESET}"
        fi
        ip="$(_local_ip)"
        [ -n "$ip" ] && kv "地址" "$ip"
        echo
        hr
        echo
        section "网站"
        mi2 1 "网站管理" 2 "新建静态网站"
        mi2 3 "新建反向代理" 4 "备份网站"
        echo
        section "系统"
        mi2 5 "nginx 服务" 6 "端口管理"
        mi2 7 "状态和日志" 8 "安装 / 卸载"
        mi2 9 "检测更新"
        echo
        mi 0 "退出"
        echo
        _menu_read "请输入编号： " || exit 0
        case "$_MENU_INPUT" in
            1) site_menu ;;
            2) create_site static; pause ;;
            3) create_site proxy; pause ;;
            4) backup_site_entry; pause ;;
            5) service_menu ;;
            6) port_menu ;;
            7) status_menu ;;
            8) install_menu ;;
            9) check_update; pause ;;
            q|Q|0) exit 0 ;;
            *) _bad_choice "请输入 0-9 之间的编号" ;;
        esac
    done
}

usage(){
    cat <<EOF
web.sh $VERSION — 独立 nginx 管理脚本（安装 / 启停 / 网站 / 反向代理）

用法：
  bash web.sh              打开管理菜单（推荐 root）
  web                      快捷方式：直接打开管理菜单（首次运行后自动装好）
  bash web.sh status       查看运行状态
  bash web.sh list         列出 web.sh 管理的网站
  bash web.sh start        启动 nginx（需 root）
  bash web.sh stop         停止 nginx（需 root）
  bash web.sh restart      重启 nginx（需 root）
  bash web.sh test         校验 nginx 配置
  bash web.sh reload       重载 nginx（需 root）
  bash web.sh check-update 检测更新（从 GitHub 仓库拉取）
  bash web.sh version      查看版本
  bash web.sh help         显示帮助

说明：
  · 网站记录存放在 ${SITE_META_DIR}，生成的配置写入 nginx 的 http include 目录
    （文件名 web-<name>.conf），不会改动你手写的其它网站。
  · 静态网站默认目录 /var/www/<name>；新建/编辑静态网站时可开启 SPA 回退
    （try_files $uri $uri/ /index.html），适合 Vue / React 等前端打包产物。
  · 远程上传：网站管理 → 选网站 → 6 远程上传，输入压缩包 URL（zip / tar.gz / tar.xz /
    tar.bz2 / tar），下载解压后自动剥离单层目录，部署到该静态网站目录（可选清空或合并覆盖）。
  · 备份：主菜单 4 备份网站（或 网站管理 → 选静态网站 → 7 备份），可打包网站文件与配置
    （存到 ${BACKUP_DIR}），并支持浏览器下载（临时起一个 HTTP 下载地址）、恢复、删除。
  · 每个网站可监听不同端口（listen <port>，默认 80）；创建/编辑/改端口时自动检查
    网站间同端口域名重叠、端口被非 nginx 进程占用（占用时询问是否继续）。
    主菜单 6「端口管理」可查看网站端口占用、修改网站端口、一键冲突检查。
  · 反向代理支持 WebSocket。
  · 适配 LXC 容器：无 systemd 时自动改用 /etc/init.d/nginx 或直接进程方式，
    无 init 环境下容器重启后需重新启动 nginx。
  · 卸载 nginx（需输入 DELETE 确认）：主菜单 8 → 2 删除 nginx 和全部网站配置记录，
    并可选择是否删除各静态网站的文件目录；主菜单 8 → 3 删除 nginx 和全部网站配置记录，仅保留网站文件。
  · 检测更新：主菜单 9 或 web check-update，从
    https://raw.githubusercontent.com/Eoyz369/WebinLXC/main/web.sh 拉取新版。
EOF
}

ensure_web_cmd(){
    local self="" target="${WEB_BIN:-/usr/local/bin/web}" dir tmp=""
    self="${BASH_SOURCE[0]:-$0}"
    case "$self" in
        */*) ;;
        *) self="$(command -v -- "$self" 2>/dev/null || true)" ;;
    esac
    if [ -L "$target" ] && [ -n "$self" ] && [ "$(readlink "$target" 2>/dev/null)" = "$self" ]; then
        return 0
    fi
    if [ -e "$target" ] && ! grep -q "web.sh" "$target" 2>/dev/null; then
        return 0
    fi
    mkdir -p "$(dirname "$target")" 2>/dev/null || return 0
    if [ -f "$self" ] && [ "${WEB_FROM_PIPE:-0}" != "1" ]; then
        dir="$(cd "$(dirname "$self")" 2>/dev/null && pwd)" || return 0
        self="${dir}/$(basename "$self")"
        [ "$self" = "$target" ] && return 0
        if ln -sf "$self" "$target" 2>/dev/null; then
            chmod +x "$target" 2>/dev/null || true
            return 0
        fi
        tmp="${target}.new.$$"
        cp -f "$self" "$tmp" 2>/dev/null || return 0
    else
        [ -n "${UPDATE_URL:-}" ] || return 0
        command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1 || return 0
        tmp="${target}.new.$$"
        _fetch_update_script "$UPDATE_URL" "$tmp" >/dev/null 2>&1 || { rm -f "$tmp" 2>/dev/null; return 0; }
        grep -q '^VERSION=' "$tmp" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 0; }
    fi
    chmod +x "$tmp" 2>/dev/null || true
    mv -f "$tmp" "$target" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 0; }
}

main(){
    detect_os
    detect_nginx_dir
    refresh_nginx_bin
    case "${1:-}" in
        "") ensure_web_cmd; menu ;;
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
