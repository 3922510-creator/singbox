#!/usr/bin/env bash
# ====================================================================
#  Sing-box 管理面板
#  版本: v3.8.9  |  快捷指令: SB / sb
# --------------------------------------------------------------------
#  特性:
#    • 同时支持 systemd（Debian/Ubuntu/RHEL）与 OpenRC（Alpine）发行版
#    • VLESS-Reality / VLESS-WS / AnyTLS-Reality / SS2022 节点管理（二维码 / 分享链接）
#    • TCP/UDP 端口转发
#    • WARP / SOCKS5 / SS 家宽出口（AI / 流媒体 / 自定义分流）
#    • 实用小工具（流媒体解锁检测 / 回程路由 / DNS / 防火墙 / Swap）
#    • 网络加速（BBR / BBRv3 拥塞控制切换 + BBRv3 内核安装）
#    • 配置校验 + 自动回滚 + 并发锁
#  备份策略: 仅当“校验通过”才刷新唯一备份(.bak)，失败备份不动
# ====================================================================

set -o pipefail

SCRIPT_VERSION="v3.8.12"
SSH_BARK_CONFIG="/etc/sb-ssh-bark.json"  # 不放进 sing-box 的配置扫描目录
SSH_BARK_UNIT="sb-ssh-bark.service"

# ---------- 颜色 ----------
RED="\033[31m"; GREEN="\033[32m"; YELLOW="\033[33m"
BLUE="\033[36m"; CYAN="\033[35m"; PLAIN="\033[0m"

# ---------- 路径 ----------
CONFIG_FILE="/etc/sing-box/config.json"
BIN_FILE="/usr/local/bin/sing-box"
PANEL_FILE="/usr/local/bin/sb"
PANEL_ALIAS="/usr/local/bin/SB"
SERVICE_FILE="/etc/systemd/system/sing-box.service"   # systemd 单元（systemd 系统）
OPENRC_FILE="/etc/init.d/sing-box"                     # OpenRC 服务脚本（Alpine 等）
SINGBOX_LOG="/var/log/sing-box.log"                    # 无 journald 时 sing-box 的输出落这里
META_DIR="/etc/sing-box/.meta"
REALITY_META="$META_DIR/reality.txt"                          # Reality 系（VLESS / AnyTLS）公钥记录: tag|public_key
WARP_META="$META_DIR/warp.json"
NODE_NAMES_META="$META_DIR/node-names.json"                  # 备注独立保存，不改 tag / 路由 / 服务配置
LOCK_FILE="/var/run/sing-box-manager.lock"

# 服务定义版本：OpenRC / systemd 脚本内容有变更时靠它自动升级旧安装（见 ensure_service_def_fresh）
SERVICE_DEF_REV="2"
RESPAWN_DELAY="10"                                        # supervise-daemon 拉起间隔（秒）

# ---------- 平台检测（发行版家族 + init 系统）----------
# 脚本主体不直接写 systemctl/apk：统一走下面的 OS_FAMILY 与 svc_* 抽象，
# 这样同一份脚本在 systemd（Debian/Ubuntu/RHEL）和 OpenRC（Alpine）上都能跑。
OS_FAMILY="unknown"
OS_ID=$(. /etc/os-release 2>/dev/null; echo "${ID:-}")
OS_LIKE=$(. /etc/os-release 2>/dev/null; echo "${ID_LIKE:-}")
case "$OS_ID $OS_LIKE" in
    *alpine*)                                             OS_FAMILY="alpine" ;;
    *debian*|*ubuntu*|*kali*|*armbian*|*raspbian*)        OS_FAMILY="debian" ;;
    *rhel*|*centos*|*fedora*|*rocky*|*almalinux*|*amzn*)  OS_FAMILY="redhat" ;;
esac
if [ "$OS_FAMILY" = "unknown" ]; then
    [ -f /etc/alpine-release ] && OS_FAMILY="alpine"
    [ -f /etc/debian_version ] && OS_FAMILY="debian"
    [ -f /etc/redhat-release ] && OS_FAMILY="redhat"
fi

if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    INIT_SYS="systemd"
elif command -v rc-service >/dev/null 2>&1; then
    INIT_SYS="openrc"
else
    INIT_SYS="none"     # 容器里没有 init：退化成 nohup 托管（重启后要手动拉起）
fi

[[ $EUID -ne 0 ]] && echo -e "${RED}错误：必须使用 root 用户运行此脚本！${PLAIN}" && exit 1

# 若通过管道/进程替换（如 bash <(curl ...)）运行，stdin 不是终端，
# read 会立即读到 EOF 导致菜单空转或直接退出（表现为“执行完就断连”）。
# 强制把 stdin 重定向到终端，保证交互菜单始终从 TTY 读取。
if [ "${1:-}" != --ssh-bark-worker ] && [ ! -t 0 ] && [ -e /dev/tty ]; then exec < /dev/tty; fi

# ==================== 服务控制抽象（systemd / OpenRC / 无 init）====================
# 全脚本统一用这几个函数管 sing-box 服务（日志同理），不再散落 systemctl/journalctl。
# OpenRC 的原始状态串：started / starting / crashed / unsupervised / stopped ...
# crashed（进程被杀）、unsupervised（supervise-daemon 也挂了）都不是“已停止”，
# 但此时 rc-service start 会回一句 “already been started” 就成功返回（见 svc_ctl 注释）。
svc_state_raw() {
    rc-service sing-box status 2>/dev/null | sed -n 's/^[[:space:]]*\* status: //p' | head -1
}

svc_active() {
    case "$INIT_SYS" in
        systemd) systemctl is-active --quiet sing-box 2>/dev/null ;;
        openrc)  # 不用管道（顶部有 set -o pipefail：grep -q 命中即退出会让上游收 SIGPIPE，
                 # 整条管道被判失败，判断会随机为假）
                 case "$(svc_state_raw)" in started|starting) return 0 ;; *) return 1 ;; esac ;;
        *)       pgrep -f "$BIN_FILE run" >/dev/null 2>&1 ;;
    esac
}

svc_ctl() {
    local act="$1"
    case "$INIT_SYS" in
        systemd) systemctl "$act" sing-box ;;
        openrc)
            # OpenRC 的坑（2026-10-11 在 Alpine 机器上实测）：sing-box 被 OOM 杀掉、
            # 或 supervise-daemon 一起挂掉后，服务状态停在 crashed/unsupervised，
            # 这时 `rc-service sing-box start` 只回一句
            # "WARNING: sing-box has already been started" 并返回 0 ——
            # 面板显示“启动成功”，实际什么都没起（也不会自愈）。
            # 所以 start/restart 前先确认真实状态，必要时清状态 + 清残留进程。
            if [ "$act" = "start" ] || [ "$act" = "restart" ]; then
                if ! svc_active; then
                    rc-service sing-box zap >/dev/null 2>&1   # 把 crashed/unsupervised 手动重置为 stopped
                    rm -f /run/sing-box.pid 2>/dev/null
                    # supervisor 被单独杀掉时会留下孤儿进程占着监听端口，
                    # 新实例会因 “address already in use” 起不来 → 清理（已确认服务未运行）
                    pkill -f "$BIN_FILE run" 2>/dev/null
                    sleep 1
                fi
            fi
            # 子 shell 里关掉锁 fd 200，避免被服务进程继承（见 acquire_lock 注释）
            ( exec 200>&- 2>/dev/null; rc-service sing-box "$act" ) ;;
        *)
            # 无 init 系统：直接 nohup 托管（Alpine 容器 / 精简 rootfs 场景）
            case "$act" in
                stop)    pkill -f "$BIN_FILE run" 2>/dev/null; return 0 ;;
                start|restart)
                    ( exec 200>&- 2>/dev/null
                      [ "$act" = "restart" ] && { pkill -f "$BIN_FILE run" 2>/dev/null; sleep 1; }
                      nohup "$BIN_FILE" run -C /etc/sing-box >>"$SINGBOX_LOG" 2>&1 &
                      echo $! > /var/run/sing-box.pid ) ;;
            esac ;;
    esac
}
svc_start()   { svc_ctl start; }
svc_stop()    { svc_ctl stop; }
svc_restart() { svc_ctl restart; }

svc_enable() {
    case "$INIT_SYS" in
        systemd) systemctl enable sing-box &>/dev/null ;;
        openrc)  rc-update add sing-box default &>/dev/null ;;
    esac
}
svc_disable() {
    case "$INIT_SYS" in
        systemd) systemctl disable sing-box &>/dev/null ;;
        openrc)  rc-update del sing-box default &>/dev/null ;;
    esac
}
svc_daemon_reload() { [ "$INIT_SYS" = "systemd" ] && systemctl daemon-reload; }

svc_status() {
    case "$INIT_SYS" in
        systemd) systemctl status sing-box --no-pager ;;
        openrc)  rc-service sing-box status
                 if grep -q "sb-service-rev=$SERVICE_DEF_REV" "$OPENRC_FILE" 2>/dev/null; then
                     echo "自愈   : 已启用（supervise-daemon 托管，进程崩溃/被 OOM 杀掉后 ${RESPAWN_DELAY}s 内自动拉起）"
                 else
                     echo -e "${YELLOW}自愈   : 未启用（服务定义是旧版，下次运行面板会自动升级）${PLAIN}"
                 fi
                 # 注意：rc-update show 的列表走 stderr；且顶部 pipefail 下不能配合 grep -q
                 case "$(rc-update show default 2>&1)" in
                     *sing-box*) echo "自启动 : 已启用（default）" ;;
                     *)          echo "自启动 : 未启用（rc-update add sing-box default）" ;;
                 esac ;;
        *)       echo "（无 systemd / OpenRC，由 nohup 直接托管）"
                 if svc_active; then echo "状态   : 运行中（PID $(cat /var/run/sing-box.pid 2>/dev/null)）"; else echo "状态   : 已停止"; fi ;;
    esac
}

svc_logs() {
    local n="${1:-100}"
    case "$INIT_SYS" in
        systemd) journalctl -u sing-box -n "$n" --no-pager ;;
        *)       if [ -f "$SINGBOX_LOG" ]; then tail -n "$n" "$SINGBOX_LOG"
                 else echo -e "${YELLOW}暂无日志（${SINGBOX_LOG} 不存在）${PLAIN}"; fi ;;
    esac
}
svc_logs_follow() {
    case "$INIT_SYS" in
        systemd) journalctl -u sing-box -f ;;
        *)       tail -f "$SINGBOX_LOG" ;;
    esac
}

# 任意服务是否在运行（firewalld / ufw 这类第三方服务用）
svc_active_name() {
    local name="$1"
    case "$INIT_SYS" in
        systemd) systemctl is-active --quiet "$name" 2>/dev/null ;;
        openrc)  case "$(rc-service "$name" status 2>&1)" in *started*) return 0 ;; *) return 1 ;; esac ;;
        *)       return 1 ;;
    esac
}

# ---------- 通用交互 ----------
pause() { echo ""; read -rp "  按回车键继续..." _ || true; }

# ====================================================================
#  UI 渲染层（v3.8 统一布局）
#  硬约束：手机 SSH 客户端 + 中文 + ANSI 会让「固定宽度右边框」错位，所以全部
#  左对齐、只用水平规则线；规则线宽度随终端自适应（手机竖屏不折行）。
#  只用基础 ANSI + 粗体/暗色，不碰 256/truecolor，保证各终端渲染一致。
# ====================================================================
BOLD="\033[1m"; DIM="\033[2m"

# 规则线宽度：优先读 $COLUMNS，退回 tput；夹在 32..54 列（手机竖屏约 40-50 列）
ui_width() {
    local w="${COLUMNS:-0}"
    case "$w" in ''|*[!0-9]*) w=0 ;; esac
    [ "$w" -eq 0 ] && w=$(tput cols 2>/dev/null || echo 44)
    case "$w" in ''|*[!0-9]*) w=44 ;; esac
    [ "$w" -lt 32 ] && w=32
    [ "$w" -gt 54 ] && w=54
    printf '%s' "$w"
}
ui_rule() {
    local w i line=''
    w=$(ui_width); i=0
    while [ "$i" -lt "$w" ]; do line="${line}─"; i=$((i+1)); done
    printf '%b%s%b\n' "${DIM}${BLUE}" "$line" "$PLAIN"
}
ui_subrule() {
    local w i line=''
    w=$(ui_width); i=0
    while [ "$i" -lt "$w" ]; do line="${line}·"; i=$((i+1)); done
    printf '%b%s%b\n' "$DIM" "$line" "$PLAIN"
}
ui_title() { printf '\n  %b▌%b %b%s%b\n' "$CYAN" "$PLAIN" "$BOLD" "$1" "$PLAIN"; }
ui_kv() { printf '  %b%-8s%b %b\n' "$DIM" "$1" "$PLAIN" "$2"; }

# 标题区：规则线 → 粗体标题 → 暗色副标题 → 状态 → 规则线
menu_header() {
    local title="$1" subtitle="${2:-}" status="${3:-}"
    clear 2>/dev/null || true
    echo ""
    ui_rule
    printf '  %b%s%b\n' "$BOLD" "$title" "$PLAIN"
    [ -n "$subtitle" ] && printf '  %b%s%b\n' "$DIM" "$subtitle" "$PLAIN"
    [ -n "$status" ] && printf '  %b状态%b %b\n' "$DIM" "$PLAIN" "$status"
    ui_rule
}

# 分组：左侧强调条 + 粗体标签
menu_section() { printf '\n  %b▌%b %b%s%b\n' "$BLUE" "$PLAIN" "$BOLD" "$1" "$PLAIN"; }
# 选项：绿色右对齐序号 + 文本
menu_option() { printf '    %b%2s)%b %b\n' "$GREEN" "$1" "$PLAIN" "$2"; }
# 返回 / 退出
menu_back() { printf '\n    %b 0)%b 返回上一级\n\n' "$YELLOW" "$PLAIN"; }
menu_exit() { printf '\n    %b 0)%b 退出脚本\n\n' "$YELLOW" "$PLAIN"; }
# 输入提示：强调箭头（EOF 返回非 0，首尾去空白）
read_menu_choice() {
    local prompt="${1:-请选择}"
    printf '%b  ❯%b %s: ' "$BLUE" "$PLAIN" "$prompt"
    read -r REPLY || return 1
    REPLY="${REPLY#"${REPLY%%[![:space:]]*}"}"
    REPLY="${REPLY%"${REPLY##*[![:space:]]}"}"
    return 0
}
menu_invalid() {
    printf '  %b无效选项，请重新输入。%b\n' "$RED" "$PLAIN"
    sleep 0.6
}

# 摘要行辅助（主菜单 / 各子菜单顶栏复用）
nodes_total_count() {
    local v a s
    v=$(count_by_type vless)
    a=$(count_by_type anytls)
    s=$(ss2022_count 2>/dev/null || echo 0)
    echo $((v + a + s + $(count_by_type vmess)))
}
nodes_summary_line() {
    local v a s m tot
    v=$(count_by_type vless)
    a=$(count_by_type anytls)
    s=$(ss2022_count 2>/dev/null || echo 0)
    m=$(count_by_type vmess)
    tot=$((v + a + s + m))
    if [ "$tot" -eq 0 ]; then
        printf '%b暂无节点%b' "$YELLOW" "$PLAIN"
    else
        printf '%b共 %s 个%b（VLESS %s · AnyTLS %s · SS2022 %s · VMess %s）' "$GREEN" "$tot" "$PLAIN" "$v" "$a" "$s" "$m"
    fi
}
warp_summary_short() {
    if [ "$(has_warp_endpoint)" -gt 0 ]; then
        local rc mode_tag=''
        rc=$(jq --arg dns "${WARP_DNS_TAG:-sb-warp-dns}" '
            (.route.rules // []) as $r |
            ([$r | to_entries[] | select(.value.action == "resolve" and .value.server == $dns) | .key][0]) as $s |
            [range(0; ($r | length)) as $i |
             select(($s == null or ($i != $s and $i != ($s + 1) and $i != ($s + 2))) and ($r[$i].outbound? // "") == "warp")] | length
        ' "$CONFIG_FILE" 2>/dev/null)
        if declare -F get_warp_stack_mode >/dev/null; then
            case "$(get_warp_stack_mode)" in
                dual) mode_tag='双栈 · ' ;;
                v4) mode_tag='WARP v4 · ' ;;
                v6) mode_tag='WARP v6 · ' ;;
            esac
        fi
        printf '%b已配置%b（%s%s 条规则）' "$GREEN" "$PLAIN" "$mode_tag" "${rc:-0}"
    else
        printf '%b未配置%b' "$YELLOW" "$PLAIN"
    fi
}
home_status_line() {
    local sb_s n_cnt fw_cnt warp_tag
    sb_s=$(get_singbox_status)
    n_cnt=$(nodes_total_count)
    fw_cnt=$(count_by_type direct)
    if [ "$(has_warp_endpoint)" -gt 0 ]; then
        warp_tag="${GREEN}WARP开${PLAIN}"
    else
        warp_tag="${DIM}WARP关${PLAIN}"
    fi
    printf '%b · 节点 %s · 转发 %s · %b' "$sb_s" "$n_cnt" "$fw_cnt" "$warp_tag"
}

# 并发锁
# 坑（2026-10-11 实测）：面板用 flock 锁住 fd 200，而它调用的 rc-service/start-stop-daemon
# 是由本进程 fork 出去的，openrc 会把 fd 200 一并继承给自己的孩子
# （supervise-daemon / sing-box 都受影响）—— 服务一起，锁就被服务进程永久持有，
# 下一次运行面板会直接报「另一个管理实例正在运行」而进不去。
# 所以：① 启动服务时把 fd 200 关掉（不传给服务进程）；② 万一已经是旧版残留状态，
# 识别出持有者是服务进程就跳过，不把用户挡在外面。
lock_holder_is_service() {
    local p pid cmd
    for p in /proc/[0-9]*; do
        pid=${p#/proc/}
        [ "$pid" = "$$" ] && continue
        for fd in "$p"/fd/*; do
            case "$(readlink "$fd" 2>/dev/null)" in
                *sing-box-manager.lock*)
                    cmd=$(tr '\0' ' ' < "$p/cmdline" 2>/dev/null)
                    case "$cmd" in
                        *sing-box*|*supervise-daemon*|*start-stop-daemon*)
                            echo -e "${YELLOW}提示：锁文件被服务进程持有（旧版面板的 fd 继承问题）：PID $pid $cmd${PLAIN}"
                            echo -e "${YELLOW}      已忽略该锁（新版面板启动服务时不再传递锁 fd）。${PLAIN}"
                            return 0 ;;
                        *)
                            echo -e "${RED}  占用者：PID $pid $cmd${PLAIN}" >&2
                            return 1 ;;
                    esac ;;
            esac
        done
    done
    return 1
}

acquire_lock() {
    mkdir -p "$(dirname "$LOCK_FILE")" 2>/dev/null
    exec 200>"$LOCK_FILE"
    if ! flock -n 200; then
        if lock_holder_is_service; then
            return 0    # 历史残留，不阻塞（服务进程不会真的和面板抢操作）
        fi
        echo -e "${RED}错误：另一个管理实例正在运行，请稍后重试。${PLAIN}"
        exit 1
    fi
}

# ==================== 依赖安装 ====================
install_dependencies() {
    local missing=0
    for cmd in curl jq wget qrencode flock bash; do
        command -v "$cmd" &>/dev/null || missing=1
    done
    [ $missing -eq 0 ] && return

    echo -e "${BLUE}正在安装必要依赖 (curl jq wget qrencode flock bash)...${PLAIN}"
    case "$OS_FAMILY" in
        debian) apt-get update -qq && apt-get install -y -qq curl jq wget ufw qrencode util-linux bash ;;
        redhat) yum install -y -q curl jq wget firewalld qrencode util-linux bash ;;
        alpine)
            apk update -q 2>/dev/null
            apk add --no-cache curl jq wget util-linux bash ca-certificates kmod iproute2
            apk_ensure_community
            # Alpine 的 qrencode 由 libqrencode-tools 提供（community 仓库）；只用于显示二维码
            apk add --no-cache libqrencode-tools 2>/dev/null \
                || echo -e "${YELLOW}提示：qrencode（二维码）未能安装，其余功能不受影响${PLAIN}"
            ;;
        *)      echo -e "${RED}未知发行版（${OS_ID:-unknown}），请手动安装：curl jq wget qrencode flock bash${PLAIN}"
                return 1 ;;
    esac
}

# Alpine 默认可能只启用了 main 仓库；community 里才有 qrencode 等包，缺了就补一行
apk_ensure_community() {
    local repos=/etc/apk/repositories base
    [ -f "$repos" ] || return 0
    grep -qE '/community$' "$repos" && return 0
    base=$(sed -n 's#^\([^#]*\)/main$#\1#p' "$repos" | head -1)
    [ -n "$base" ] || return 0
    printf '%s/community\n' "$base" >> "$repos"
    echo -e "${BLUE}已为 Alpine 启用 community 仓库：${base}/community${PLAIN}"
}

# ==================== 安全读取与配置管理 ====================
ensure_config() {
    mkdir -p /etc/sing-box "$META_DIR" || return 1
    if [ -e "$CONFIG_FILE" ] || [ -L "$CONFIG_FILE" ]; then
        if [ ! -f "$CONFIG_FILE" ] || ! jq -e 'type == "object"' "$CONFIG_FILE" >/dev/null 2>&1; then
            printf '配置文件损坏或不是 JSON 对象：%s；原文件与备份保持不变，请先修复或恢复。\n' "$CONFIG_FILE" >&2
            return 1
        fi
    else
        # 仅初始化不存在的配置；已存在但损坏的文件绝不能自动覆盖。
        (umask 077; set -o noclobber; cat > "$CONFIG_FILE" <<'EOF'
{
  "log": {"level": "info", "timestamp": true},
  "inbounds": [],
  "outbounds": [{"type": "direct", "tag": "direct"}],
  "route": {"rules": []}
}
EOF
        ) || return 1
    fi
    chmod 600 "$CONFIG_FILE"
}

inbound_count() {
    local c
    c=$(jq '.inbounds | length' "$CONFIG_FILE" 2>/dev/null)
    [[ "$c" =~ ^[0-9]+$ ]] && echo "$c" || echo "0"
}

inbound_field() {
    jq -r ".inbounds[$1].$2 // \"\"" "$CONFIG_FILE" 2>/dev/null
}

count_by_type() {
    local c
    c=$(jq --arg t "$1" '[.inbounds[] | select(.type == $t)] | length' "$CONFIG_FILE" 2>/dev/null)
    [[ "$c" =~ ^[0-9]+$ ]] && echo "$c" || echo "0"
}

save_and_check_config() {
    local new_json="$1"
    local test_file
    # 在同一目录准备候选配置，校验后用 rename 原子替换。
    test_file=$(mktemp "${CONFIG_FILE%/*}/.sb-config.XXXXXX") || return 1
    chmod 600 "$test_file" 2>/dev/null || true
    if ! printf '%s\n' "$new_json" > "$test_file"; then
        rm -f "$test_file"
        return 1
    fi

    echo -e "${BLUE}正在校验配置...${PLAIN}"
    if ! "$BIN_FILE" check -c "$test_file" &>/dev/null; then
        echo -e "${RED}配置校验失败，以下为错误详情：${PLAIN}"
        "$BIN_FILE" check -c "$test_file"
        rm -f "$test_file"
        echo -e "${YELLOW}已放弃更改：原配置与备份均保持不变。${PLAIN}"
        return 1
    fi

    if [ -f "$CONFIG_FILE" ] && jq empty "$CONFIG_FILE" 2>/dev/null; then
        if ! install -m 600 "$CONFIG_FILE" "${CONFIG_FILE}.bak"; then
            rm -f "$test_file"
            return 1
        fi
    fi
    if ! mv -f -- "$test_file" "$CONFIG_FILE"; then
        rm -f "$test_file"
        return 1
    fi

    echo -e "${GREEN}配置校验通过，已保存；备份已刷新为上一版配置。${PLAIN}"
    return 0
}

apply_config_and_restart() {
    local new_json="$1" was_active=0 restore_file
    if svc_active; then was_active=1; fi
    save_and_check_config "$new_json" || return 1
    if svc_restart && sleep 1 && svc_active; then
        return 0
    fi
    printf '%b服务重启未生效，正在恢复上一份配置。%b\n' "$RED" "$PLAIN" >&2
    if [ -f "${CONFIG_FILE}.bak" ] && jq empty "${CONFIG_FILE}.bak" 2>/dev/null; then
        restore_file=$(mktemp "${CONFIG_FILE%/*}/.sb-restore.XXXXXX") || return 1
        if ! install -m 600 "${CONFIG_FILE}.bak" "$restore_file" || ! mv -f -- "$restore_file" "$CONFIG_FILE"; then
            rm -f -- "$restore_file"
            printf '自动恢复失败；备份仍在 %s.bak。\n' "$CONFIG_FILE" >&2
            return 1
        fi
    else
        printf '未找到有效备份，无法自动恢复配置。\n' >&2
        return 1
    fi
    if (( was_active )); then
        if ! { svc_restart && sleep 1 && svc_active; }; then
            printf '配置已恢复，但服务未能恢复运行，请查看日志。\n' >&2
        fi
    elif svc_active; then
        svc_stop || printf '配置已恢复，但未能恢复原来的停止状态。\n' >&2
    fi
    return 1
}

rollback_config() {
    if [ ! -f "${CONFIG_FILE}.bak" ]; then
        echo -e "${RED}未找到备份文件，无法回滚。${PLAIN}"
        return 1
    fi
    if ! jq empty "${CONFIG_FILE}.bak" 2>/dev/null; then
        echo -e "${RED}备份文件语法异常，拒绝回滚。${PLAIN}"
        return 1
    fi
    install -m 600 "${CONFIG_FILE}.bak" "$CONFIG_FILE" || return 1
    if svc_restart && sleep 1 && svc_active; then
        echo -e "${GREEN}已回滚到上一次有效配置并重启服务。${PLAIN}"
    else
        echo -e "${RED}已回滚配置，但服务重启失败，请查看日志：${PLAIN}"
        svc_logs 20
        return 1
    fi
}

# ==================== 辅助工具函数 ====================
validate_port() { [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }

port_in_use() {
    local p="$1" n
    if [ -f "$CONFIG_FILE" ]; then
        n=$(jq --argjson p "$p" '[.inbounds[]? | select(.listen_port == $p)] | length' "$CONFIG_FILE" 2>/dev/null)
        [ "${n:-0}" -gt 0 ] && return 0
    fi
    if command -v ss >/dev/null 2>&1; then
        ss -tuln 2>/dev/null | awk -v p="$p" 'NR > 1 && $5 ~ ("(^|:|\\])" p "$") {found=1; exit} END {exit !found}' && return 0
    elif command -v netstat >/dev/null 2>&1; then
        netstat -tuln 2>/dev/null | awk -v p="$p" 'NR > 2 && $4 ~ ("(^|:|\\])" p "$") {found=1; exit} END {exit !found}' && return 0
    fi
    return 1
}

is_valid_ip() {
    local ip="$1" o seg
    if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        local IFS=.
        read -r -a o <<< "$ip"
        for seg in "${o[@]}"; do
            (( 10#$seg >= 0 && 10#$seg <= 255 )) || return 1
        done
        return 0
    fi
    if [[ "$ip" == *:*:* && "$ip" =~ ^[0-9A-Fa-f:]+$ && "$ip" != *:::* ]]; then
        return 0
    fi
    return 1
}

format_url_host() {
    local host="$1"
    if [[ "$host" == *:* && "$host" != \[*\] ]]; then
        printf '[%s]' "$host"
    else
        printf '%s' "$host"
    fi
}

get_public_ip() {
    local ip="" candidate url
    for url in "https://api.ipify.org" "https://ipv4.icanhazip.com" "https://api64.ipify.org"; do
        if [[ "$url" == *api64* ]]; then
            candidate=$(curl -fsS -6 --connect-timeout 3 --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]')
        else
            candidate=$(curl -fsS -4 --connect-timeout 3 --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]')
        fi
        if is_valid_ip "$candidate"; then
            ip="$candidate"
            break
        fi
    done
    printf '%s\n' "${ip:-127.0.0.1}"
}

# 返回 0=已处理，1=失败，2=未自动处理；绝不将未识别的防火墙报告为已放行。
open_firewall_port() {
    local port="$1" network="${2:-tcp,udp}" proto tool status
    local protocols=()
    validate_port "$port" || return 1
    case "$network" in
        tcp|udp) protocols=("$network") ;;
        tcp,udp) protocols=(tcp udp) ;;
        *) printf '不支持的端口协议：%s\n' "$network" >&2; return 1 ;;
    esac
    if command -v ufw &>/dev/null && [[ $(LC_ALL=C ufw status 2>/dev/null) == 'Status: active'* ]]; then
        for proto in "${protocols[@]}"; do
            ufw allow "$port/$proto" &>/dev/null || return 1
        done
    elif command -v firewall-cmd &>/dev/null && svc_active_name firewalld; then
        for proto in "${protocols[@]}"; do
            firewall-cmd --zone=public --add-port="$port/$proto" --permanent &>/dev/null || return 1
        done
        firewall-cmd --reload &>/dev/null || return 1
    else
        # 原生 nftables / 自定义链无法安全推断。仅对明确的 DROP 默认策略补规则。
        for tool in iptables ip6tables; do
            command -v "$tool" &>/dev/null || continue
            status=$("$tool" -S INPUT 2>/dev/null) || continue
            case "$status" in
                *'-P INPUT DROP'*)
                    for proto in "${protocols[@]}"; do
                        "$tool" -C INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null ||
                            "$tool" -I INPUT -p "$proto" --dport "$port" -j ACCEPT || return 1
                    done ;;
            esac
        done
        printf '原生防火墙仅尝试补充 IPv4/IPv6 INPUT DROP 放行；未核实自定义链、nftables 或持久化，请人工检查 %s/%s。\n' "$port" "$network" >&2
        return 2
    fi
}

report_firewall_port() {
    local port="$1" network="$2" rc=0
    open_firewall_port "$port" "$network" || rc=$?
    case "$rc" in
        0) printf '防火墙：已放行 %s/%s（云安全组需另行核对）。\n' "$port" "$network" ;;
        1) printf '防火墙：放行失败或仅部分成功，请检查 %s/%s；节点配置已保留。\n' "$port" "$network" >&2 ;;
        *) printf '防火墙：未确认自动放行，请检查 %s/%s 及云安全组。\n' "$port" "$network" >&2 ;;
    esac
}

get_singbox_status() {
    if [ ! -f "$BIN_FILE" ]; then echo -e "${RED}未安装${PLAIN}"; return; fi
    local ver
    ver=$($BIN_FILE version 2>/dev/null | head -n1 | awk '{print $3}')
    if svc_active; then
        echo -e "${GREEN}运行中 [v${ver}]${PLAIN}"
    else
        echo -e "${YELLOW}已停止 [v${ver}]${PLAIN}"
    fi
}

# 启动服务并核对结果：OpenRC 在 crashed/unsupervised 残留状态下 start 会“成功返回但没起来”，
# 所以不能只看 rc-service 的返回码，必须回头确认真实运行状态。
start_service() {
    if [ ! -f "$BIN_FILE" ]; then echo -e "${RED}尚未安装 Sing-box！${PLAIN}"; return 1; fi
    echo -e "${BLUE}正在启动 sing-box...${PLAIN}"
    svc_start
    sleep 2
    if svc_active; then
        echo -e "${GREEN}启动成功！当前状态: $(get_singbox_status)${PLAIN}"
    else
        echo -e "${RED}启动失败：服务仍未运行，请按下面的日志定位（末尾 20 行）：${PLAIN}"
        svc_logs 20
        return 1
    fi
}

restart_service() {
    if [ ! -f "$BIN_FILE" ]; then echo -e "${RED}尚未安装 Sing-box！${PLAIN}"; return 1; fi
    echo -e "${BLUE}正在重启 sing-box...${PLAIN}"
    svc_restart
    sleep 1
    if svc_active; then
        echo -e "${GREEN}重启成功！当前状态: $(get_singbox_status)${PLAIN}"
    else
        echo -e "${RED}重启失败！请查看日志排查：${PLAIN}"
        svc_logs 20
        return 1
    fi
}

read_valid_port() {
    local prompt="$1" default="$2" check_dup="${3:-1}" p
    while true; do
        read -rp "$prompt" p || return 1
        p=${p:-$default}
        if ! [[ "$p" =~ ^[0-9]{1,5}$ ]] || ! validate_port "$((10#$p))"; then
            echo -e "${RED}端口无效！${PLAIN}" >&2
            continue
        fi
        p=$((10#$p))
        if [ "$check_dup" == "1" ] && port_in_use "$p"; then
            echo -e "${RED}端口 $p 已被占用！${PLAIN}" >&2
            continue
        fi
        echo "$p"; return 0
    done
}

# 核心版本是否 >= $1（如 1.12.0）：用 awk 逐段比较，不依赖 GNU sort -V（Alpine 的 busybox sort 没有 -V）
singbox_version_ge() {
    local want="$1" cur
    cur=$("$BIN_FILE" version 2>/dev/null | head -n1 | awk '{print $3}')
    [ -n "$cur" ] || return 1
    awk -v a="$cur" -v b="$want" 'BEGIN{
        sub(/^v/, "", a); sub(/^v/, "", b)
        split(a, x, "."); split(b, y, ".")
        for (i = 1; i <= 3; i++) {
            if ((x[i] + 0) > (y[i] + 0)) exit 0
            if ((x[i] + 0) < (y[i] + 0)) exit 1
        }
        exit 0
    }'
}

save_reality_meta()   { mkdir -p "$META_DIR"; echo "$1|$2" >> "$REALITY_META"; }
get_reality_pubkey() (
    # 导出是只读操作；元数据丢失时从同一入站的现有私钥恢复公钥。
    set +x
    set -o pipefail
    local tag="$1" kind="$2" public_key private_key
    if [ -r "$REALITY_META" ]; then
        public_key=$(awk -F '|' -v tag="$tag" '$1 == tag { key = $2 } END { print key }' "$REALITY_META")
        if [[ "$public_key" =~ ^[A-Za-z0-9_-]{43}$ ]]; then
            printf '%s\n' "$public_key"
            return 0
        fi
    fi

    command -v openssl >/dev/null 2>&1 || return 1
    private_key=$(jq -er --arg tag "$tag" --arg kind "$kind" '
        .inbounds[]? | select(.tag == $tag and .type == $kind and .tls.reality.enabled == true)
        | .tls.reality.private_key | strings
    ' "$CONFIG_FILE") || return 1
    [[ "$private_key" =~ ^[A-Za-z0-9_-]{43}$ ]] || return 1
    public_key=$(
        {
            # RFC 8410: PKCS#8 X25519 DER prefix, followed by the 32-byte key.
            printf '\060\056\002\001\000\060\005\006\003\053\145\156\004\042\004\040'
            printf '%s=\n' "$private_key" | tr '_-' '/+' | base64 -d
        } | openssl pkey -inform DER -pubout -outform DER |
            tail -c 32 | openssl base64 -A | tr '/+' '_-' | tr -d '='
    ) || return 1
    [[ "$public_key" =~ ^[A-Za-z0-9_-]{43}$ ]] || return 1
    printf '%s\n' "$public_key"
)
remove_reality_meta() {
    [ -f "$REALITY_META" ] || return 0
    grep -vF "$1|" "$REALITY_META" > "${REALITY_META}.tmp" 2>/dev/null
    mv "${REALITY_META}.tmp" "$REALITY_META"
}

# 备注只影响展示与链接片段；旧节点没有记录时沿用 tag。
node_display_name() {
    local name
    name=$(jq -er --arg tag "$1" '.[$tag] | select(type == "string" and length > 0)' "$NODE_NAMES_META" 2>/dev/null) || name="$1"
    printf '%s' "$name"
}

read_node_name() {
    local name
    while true; do
        read -rp "节点备注（最多 80 字，留空使用默认名称）: " name || return 1
        if [ "${#name}" -gt 80 ] || [[ "$name" =~ [[:cntrl:]] ]]; then
            printf '备注不能超过 80 字或包含控制字符。\n' >&2
            continue
        fi
        printf '%s' "$name"
        return 0
    done
}

save_node_name() {
    local tag="$1" name="$2" tmp
    mkdir -p "$META_DIR" || return 1
    tmp=$(mktemp "${NODE_NAMES_META}.tmp.XXXXXX") || return 1
    # 损坏的备注文件不得被覆盖；写入失败保留原文件。
    if { if [ -e "$NODE_NAMES_META" ]; then cat "$NODE_NAMES_META"; else printf '{}'; fi; } |
        jq -e --arg tag "$tag" --arg name "$name" '
            if type != "object" then error("备注文件必须是对象")
            elif $name == "" then del(.[$tag]) else .[$tag] = $name end
        ' > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$NODE_NAMES_META"; then
        return 0
    fi
    rm -f "$tmp"
    printf '保存节点备注失败，原备注未变。\n' >&2
    return 1
}

node_link_fragment() {
    node_display_name "$1" | jq -sRr '@uri'
}

rename_node() {
    local idx tag name
    idx=$(prompt_delete_index "要修改备注的节点" node)
    [ -n "$idx" ] || return 0
    tag=$(inbound_field "$idx" tag)
    printf '  当前备注: %s\n  内部标识: %s\n' "$(node_display_name "$tag")" "$tag"
    name=$(read_node_name) || return 1
    if save_node_name "$tag" "$name"; then
        printf '  %b备注已更新为：%s（无需重启；已导入客户端的旧名称不会自动更新）%b\n' "$GREEN" "$(node_display_name "$tag")" "$PLAIN"
    else
        return 1
    fi
}

# ==================== 列表选择 ====================
inbound_node_type() {
    local type
    type=$(inbound_field "$1" type)
    # 仅把面板生成的 Shadowsocks 入站列入节点操作。
    if [[ "$type" == shadowsocks && $(inbound_field "$1" tag) == ss2022-* ]]; then
        type=ss2022
    fi
    printf '%s\n' "$type"
}

prompt_delete_index() {
    local title="$1" filter_type="$2"
    local total idxs=() i=0 n=0

    total=$(inbound_count)
    while [ $i -lt "$total" ]; do
        local t
        t=$(inbound_node_type "$i")
        if [ "$t" == "$filter_type" ] || { [ "$filter_type" = node ] && [[ "$t" = vless || "$t" = anytls || "$t" = ss2022 || "$t" = vmess ]]; }; then
            idxs+=("$i")
        fi
        i=$((i+1))
    done

    if [ ${#idxs[@]} -eq 0 ]; then
        echo -e "  ${YELLOW}没有可操作的${title}。${PLAIN}" >&2
        echo ""
        return
    fi

    echo -e "\n  ${CYAN}▌ 请选择${title}${PLAIN}" >&2
    for real in "${idxs[@]}"; do
        n=$((n+1))
        local tag port nt display extra=""
        tag=$(inbound_field "$real" "tag")
        port=$(inbound_field "$real" "listen_port")
        nt=$(inbound_node_type "$real")
        display="$tag"
        case "$nt" in
            vless)
                display=$(node_display_name "$tag")
                extra=" [VLESS]"
                if [ "$(jq -r --argjson i "$real" '.inbounds[$i].transport.type // ""' "$CONFIG_FILE")" = ws ]; then
                    extra=" [VLESS-WS]"
                fi
                ;;
            anytls) display=$(node_display_name "$tag"); extra=" [AnyTLS]" ;;
            ss2022) display=$(node_display_name "$tag"); extra=" [SS2022]" ;;
            vmess) display=$(node_display_name "$tag"); extra=" [VMess]" ;;
            direct)
                local rip rp
                rip=$(inbound_field "$real" "override_address")
                rp=$(inbound_field "$real" "override_port")
                extra=" -> ${rip}:${rp}"
                ;;
        esac
        printf '    %b%2s)%b %s%s (端口: %s)\n' "$GREEN" "$n" "$PLAIN" "$display" "$extra" "$port" >&2
    done
    printf '\n' >&2

    local choice
    read -rp "  请输入序号 (0 或回车取消): " choice || { echo ""; return; }
    [[ -z "$choice" || "$choice" == "0" ]] && { echo ""; return; }
    if ! [[ "$choice" =~ ^[1-9][0-9]*$ && ${#choice} -le ${#n} && choice -le n ]]; then
        echo -e "  ${RED}无效序号！${PLAIN}" >&2
        echo ""
        return
    fi
    echo "${idxs[$((choice-1))]}"
}

# ==================== 系统管理 ====================
install_singbox() {
    ensure_config || return 1
    echo -e "${BLUE}正在获取最新版 Sing-box...${PLAIN}"
    local tag arch url tmp new_bin old_bin="" bin_dir stage_bin
    tag=$(curl -fsSL --connect-timeout 10 --max-time 20 https://api.github.com/repos/SagerNet/sing-box/releases/latest \
        | jq -r '.tag_name // empty' 2>/dev/null)
    if [[ -z "$tag" || ! "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+ ]]; then
        echo -e "${RED}获取最新版本失败（GitHub API 限流或网络异常），已取消安装/更新。${PLAIN}"
        return 1
    fi

    case "$(uname -m)" in
        x86_64|amd64)   arch="amd64" ;;
        aarch64|arm64)  arch="arm64" ;;
        armv7l)         arch="armv7" ;;
        *) echo -e "${RED}不支持的架构：$(uname -m)${PLAIN}"; return 1 ;;
    esac

    url="https://github.com/SagerNet/sing-box/releases/download/${tag}/sing-box-${tag#v}-linux-${arch}.tar.gz"
    echo -e "${BLUE}下载: ${url}${PLAIN}"

    tmp=$(mktemp -d /tmp/sb-install-XXXXXX) || return 1
    if ! curl -fSL --connect-timeout 15 --max-time 300 -o "$tmp/sing-box.tar.gz" "$url"; then
        rm -rf -- "$tmp"
        echo -e "${RED}下载失败，原核心未改动。${PLAIN}"
        return 1
    fi
    if ! tar -xzf "$tmp/sing-box.tar.gz" -C "$tmp"; then
        rm -rf -- "$tmp"
        echo -e "${RED}解压失败，原核心未改动。${PLAIN}"
        return 1
    fi

    new_bin="$tmp/sing-box-${tag#v}-linux-${arch}/sing-box"
    if [ ! -f "$new_bin" ]; then
        rm -rf -- "$tmp"
        echo -e "${RED}压缩包内未找到 sing-box 二进制，原核心未改动。${PLAIN}"
        return 1
    fi
    chmod +x "$new_bin"

    # 官方发布的 linux 二进制是 glibc 构建（interpreter /lib64/ld-linux-x86-64.so.2），
    # Alpine 是 musl：不装兼容层直接跑会报 “not found”。这里先在临时目录实测，不行就补 gcompat。
    if ! "$new_bin" version >/dev/null 2>&1; then
        if [ "$OS_FAMILY" = "alpine" ]; then
            echo -e "${YELLOW}官方二进制是 glibc 构建，Alpine（musl）需要 gcompat 兼容层，正在安装...${PLAIN}"
            apk add --no-cache gcompat libc6-compat
        fi
    fi
    if ! "$new_bin" version >/dev/null 2>&1; then
        echo -e "${RED}新二进制无法在当前系统上运行，原核心未改动。${PLAIN}"
        "$new_bin" version 2>&1 | head -3
        if [ "$OS_FAMILY" = "alpine" ]; then
            echo -e "${YELLOW}   Alpine 两条路：1) apk add gcompat libc6-compat；2) 用发行版自带包 apk add sing-box（musl 原生，版本略旧）${PLAIN}"
        fi
        rm -rf -- "$tmp"
        return 1
    fi

    # 若已有配置，先用新二进制校验兼容性，避免升级后配置直接不兼容挂掉
    if [ -f "$CONFIG_FILE" ] && jq empty "$CONFIG_FILE" 2>/dev/null; then
        if ! "$new_bin" check -c "$CONFIG_FILE" >/dev/null 2>&1; then
            echo -e "${RED}当前配置与新版本 ${tag} 不兼容，已取消更新（原核心未改动）：${PLAIN}"
            "$new_bin" check -c "$CONFIG_FILE"
            rm -rf -- "$tmp"
            return 1
        fi
    fi

    mkdir -p /etc/sing-box
    bin_dir="${BIN_FILE%/*}"
    if [ -f "$BIN_FILE" ]; then
        old_bin="$tmp/sing-box.old"
        cp -p -- "$BIN_FILE" "$old_bin" || { rm -rf -- "$tmp"; return 1; }
    fi
    stage_bin=$(mktemp "${bin_dir}/.sing-box.new.XXXXXX") || { rm -rf -- "$tmp"; return 1; }
    if ! install -m 755 "$new_bin" "$stage_bin" || ! mv -f -- "$stage_bin" "$BIN_FILE"; then
        rm -f -- "$stage_bin"
        rm -rf -- "$tmp"
        echo -e "${RED}安装二进制失败。${PLAIN}"
        return 1
    fi

    if [ "$INIT_SYS" != "systemd" ] || [ ! -f "$SERVICE_FILE" ]; then
        install_service_file
    fi
    ensure_config || return 1
    if svc_restart && sleep 1 && svc_active; then
        rm -rf -- "$tmp"
        echo -e "${GREEN}安装/更新成功！版本: ${tag}${PLAIN}"
        return 0
    fi

    echo -e "${RED}新版本 ${tag} 启动失败！${PLAIN}"
    if [ -n "$old_bin" ] && [ -f "$old_bin" ]; then
        echo -e "${YELLOW}正在回滚到上一版核心...${PLAIN}"
        if install -m 755 "$old_bin" "$BIN_FILE" && svc_restart && sleep 1 && svc_active; then
            echo -e "${YELLOW}已回滚到上一版核心并恢复运行。${PLAIN}"
        else
            echo -e "${RED}回滚后服务仍未运行，请查看日志排查：${PLAIN}"
            svc_logs 20
        fi
    else
        svc_logs 20
    fi
    rm -rf -- "$tmp"
    return 1
}

# 按 init 系统写服务定义：systemd → unit 文件；OpenRC → /etc/init.d + rc-update；
# 两者都没有（容器/精简 rootfs）则给提示，由 svc_ctl 用 nohup 托管。
install_service_file() {
    case "$INIT_SYS" in
        systemd)
            [ -f "$SERVICE_FILE" ] && return 0
            cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Sing-box Service
After=network.target nss-lookup.target

[Service]
User=root
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_SYS_PTRACE CAP_DAC_READ_SEARCH
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_SYS_PTRACE CAP_DAC_READ_SEARCH
ExecStart=$BIN_FILE run -C /etc/sing-box
Restart=on-failure
RestartSec=10
LimitNOFILE=infinity

[Install]
WantedBy=multi-user.target
EOF
            svc_daemon_reload
            svc_enable
            ;;
        openrc)
            cat > "$OPENRC_FILE" <<EOF
#!/sbin/openrc-run
# sb-service-rev=$SERVICE_DEF_REV
# Sing-box 服务（OpenRC / Alpine）
# 由 sb 管理面板生成；手动改完请 rc-service sing-box restart

description="Sing-box Service"

command="$BIN_FILE"
command_args="run -C /etc/sing-box"
command_user="root:root"
# 用 supervise-daemon 托管：sing-box 被 OOM 杀掉 / 崩溃后 $RESPAWN_DELAY 秒内自动拉起。
# 注意别改回 command_background="yes"：那种写法进程死了服务会卡在 crashed，
# rc-service start 还会回 “already been started” 假成功（2026-10-11 实测）。
supervisor="supervise-daemon"
respawn_delay="$RESPAWN_DELAY"
respawn_max="0"          # 0 = 不限制重启次数
pidfile="/run/sing-box.pid"
output_log="$SINGBOX_LOG"
error_log="$SINGBOX_LOG"

need_root="yes"

depend() {
    need net
    after firewall
}
EOF
            chmod +x "$OPENRC_FILE"
            svc_enable
            echo -e "${GREEN}已生成 OpenRC 服务：${OPENRC_FILE}（开机自启已加入 default runlevel；崩溃自动拉起）${PLAIN}"
            ;;
        *)
            echo -e "${YELLOW}未检测到 systemd / OpenRC：sing-box 将由 nohup 直接托管（重启后需手动拉起）。${PLAIN}"
            echo -e "   手动启动：nohup $BIN_FILE run -C /etc/sing-box >> $SINGBOX_LOG 2>&1 &"
            ;;
    esac
}

# 旧安装的服务定义升级：老版本面板写的 OpenRC 脚本是 command_background（无 supervisor），
# 进程崩溃后不会自愈、启动还会假成功。检测到旧定义就重写一份（先备份，不重启服务，
# 下次重启即生效），避免必须重装核心才能拿到修复。
ensure_service_def_fresh() {
    [ "$INIT_SYS" = "openrc" ] || return 0
    [ -f "$OPENRC_FILE" ] || return 0
    grep -q "sb-service-rev=$SERVICE_DEF_REV" "$OPENRC_FILE" 2>/dev/null && return 0
    local bak; bak="${OPENRC_FILE}.bak-$(date +%Y%m%d-%H%M%S)"
    cp -a "$OPENRC_FILE" "$bak" 2>/dev/null
    install_service_file >/dev/null 2>&1
    echo -e "${YELLOW}已更新 OpenRC 服务定义（旧版缺陷：进程崩溃后不自愈、启动可能假成功）${PLAIN}"
    echo -e "  备份：${bak}；重启一次服务后新定义生效（面板「重启服务」或 rc-service sing-box restart）"
}

uninstall_singbox() {
    local mode="${1:-core}" c config_dir="${CONFIG_FILE%/*}"
    printf '将停止并卸载 Sing-box 核心和服务，并删除 %s（含节点、规则和备份）。防火墙规则不变。\n' "$config_dir"
    if [ "$mode" = full ]; then
        printf '同时删除 %s 和 %s，并退出面板。\n' "$PANEL_FILE" "$PANEL_ALIAS"
    fi
    read -rp '确认卸载？[y/N]: ' c || return 0
    [[ "$c" == y ]] || return 0
    if svc_active || [ -f "$SERVICE_FILE" ] || [ -f "$OPENRC_FILE" ]; then
        if ! svc_stop || svc_active; then
            printf '未能停止服务，未删除脚本或配置。\n' >&2
            return 1
        fi
        svc_disable
    fi
    rm -f -- "$SERVICE_FILE" "$OPENRC_FILE" "$BIN_FILE" || return 1
    if [ "$INIT_SYS" = systemd ]; then
        svc_daemon_reload || return 1
    fi
    rm -rf -- "$config_dir" || return 1
    if [ "$mode" = full ]; then
        rm -f -- "$PANEL_FILE" "$PANEL_ALIAS" || return 1
        printf '已卸载核心、服务、配置和面板。\n'
        exit 0
    fi
    printf '已卸载核心、服务和配置；面板保留。\n'
}

show_service_status() {
    [ ! -f "$BIN_FILE" ] && echo -e "  ${RED}尚未安装 Sing-box！${PLAIN}" && return
    echo -e "\n  ${CYAN}▌ Sing-box 服务状态${PLAIN}"
    svc_status
}

show_full_config() {
    echo -e "\n  ${CYAN}▌ 完整配置文件 (${CONFIG_FILE})${PLAIN}"
    [ -f "$CONFIG_FILE" ] && cat "$CONFIG_FILE" || echo -e "  ${RED}配置文件不存在！${PLAIN}"
}

view_logs() {
    echo -e "\n  ${CYAN}▌ Sing-box 日志 (最近 100 行)${PLAIN}"
    svc_logs 100
    ui_subrule
    read -rp "  是否进入实时日志? (Ctrl+C 退出) [y/N]: " f || return 0
    [[ "$f" =~ ^[Yy]$ ]] && svc_logs_follow
}

# ==================== 节点操作 ====================
add_reality_node() {
    [ ! -f "$BIN_FILE" ] && echo -e "${RED}请先安装 Sing-box！${PLAIN}" && return 1
    ensure_config || return 1

    echo -e "\n  ${CYAN}▌ 添加 VLESS-Reality 节点${PLAIN}"
    local port
    port=$(read_valid_port "监听端口 [默认 443]: " 443 1) || return 1

    read -rp "伪装域名 SNI [默认 yahoo.com]: " sni || return 1
    sni=${sni:-yahoo.com}

    echo -e "${BLUE}正在生成密钥对...${PLAIN}"
    local key_output private_key public_key uuid short_id
    key_output=$("$BIN_FILE" generate reality-keypair 2>/dev/null) || { echo -e "${RED}生成 Reality 密钥对失败！${PLAIN}" >&2; return 1; }
    private_key=$(echo "$key_output" | grep "PrivateKey" | awk '{print $2}' | tr -d '"')
    public_key=$(echo  "$key_output" | grep "PublicKey"  | awk '{print $2}' | tr -d '"')
    uuid=$("$BIN_FILE" generate uuid 2>/dev/null)
    short_id=$("$BIN_FILE" generate rand 8 --hex 2>/dev/null)
    if [[ -z "$private_key" || -z "$public_key" || -z "$uuid" || -z "$short_id" ]]; then
        echo -e "${RED}生成节点密钥或参数失败！${PLAIN}" >&2
        return 1
    fi

    local tag="vless-reality-$port" name
    name=$(read_node_name) || return 1
    local temp_json
    temp_json=$(jq --argjson port "$port" --arg uuid "$uuid" --arg pk "$private_key" \
                   --arg sni "$sni" --arg sid "$short_id" --arg tag "$tag" \
                   '.inbounds += [{
                       "type": "vless", "tag": $tag, "listen": "::", "listen_port": $port,
                       "users": [{"uuid": $uuid, "flow": "xtls-rprx-vision"}],
                       "tls": {
                           "enabled": true, "server_name": $sni,
                           "reality": {
                               "enabled": true, "private_key": $pk, "short_id": [$sid],
                               "handshake": {"server": $sni, "server_port": 443}
                           }
                       }
                   }]' "$CONFIG_FILE") || return 1

    if apply_config_and_restart "$temp_json"; then
        save_reality_meta "$tag" "$public_key"
        save_node_name "$tag" "$name" || printf '节点已创建，但备注保存失败，可稍后重新设置。\n' >&2
        report_firewall_port "$port" tcp
        local ip host
        ip=$(get_public_ip)
        host=$(format_url_host "$ip")
        local link="vless://$uuid@$host:$port?encryption=none&flow=xtls-rprx-vision&security=reality&sni=$sni&fp=chrome&pbk=$public_key&sid=$short_id&type=tcp#$(node_link_fragment "$tag")"
        printf '节点备注   : %s\n' "$(node_display_name "$tag")"
        echo -e "  ${GREEN}节点配置已保存，服务已启动；防火墙结果见上方。${PLAIN}"
        declare -F ui_subrule >/dev/null && ui_subrule
        echo -e "  服务器 IP  : ${BLUE}$ip${PLAIN}"
        echo -e "  端口       : ${BLUE}$port${PLAIN}"
        echo -e "  UUID       : ${BLUE}$uuid${PLAIN}"
        echo -e "  公钥 (PK)  : ${BLUE}$public_key${PLAIN}"
        echo -e "  ShortId    : ${BLUE}$short_id${PLAIN}"
        echo -e "  SNI        : ${BLUE}$sni${PLAIN}"
        echo -e "  分享链接   : ${YELLOW}$link${PLAIN}"
        declare -F ui_subrule >/dev/null && ui_subrule

        if command -v qrencode &>/dev/null; then
            read -rp "  是否显示二维码？[y/N]: " show_qr || return 0
            if [[ "$show_qr" =~ ^[Yy]$ ]]; then
                echo -e "  ${BLUE}二维码:${PLAIN}"
                qrencode -t ANSIUTF8 "$link"
            fi
        fi
    else
        return 1
    fi
}

vless_ws_link() {
    local uuid="$1" host="$2" port="$3" path="$4" fragment encoded_path
    fragment=$(node_link_fragment "$5") || return 1
    encoded_path=$(jq -nr --arg path "$path" '$path | @uri') || return 1
    printf 'vless://%s@%s:%s?encryption=none&security=none&type=ws&path=%s#%s' \
        "$uuid" "$host" "$port" "$encoded_path" "$fragment"
}

read_vless_ws_uuid() {
    local value
    while true; do
        read -r -p "  $1" value || return 1
        if [ -z "$value" ]; then
            if [ "$#" -gt 1 ]; then printf '%s\n' "$2"; else "$BIN_FILE" generate uuid; fi
            return $?
        fi
        if [[ "$value" =~ ^[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$ ]]; then
            printf '%s\n' "${value,,}"
            return 0
        fi
        printf '  UUID 格式不正确，应为 8-4-4-4-12 位十六进制。\n' >&2
    done
}

read_vless_ws_path() {
    local value
    while true; do
        read -r -p "  $1" value || return 1
        if [ -z "$value" ]; then printf '%s\n' "$2"; return 0; fi
        if [[ ${#value} -le 200 && "$value" =~ ^(/[A-Za-z0-9_-]+)+$ ]]; then
            printf '%s\n' "$value"
            return 0
        fi
        printf '  路径须以 / 开头，最多 200 字符，每段只允许字母、数字、下划线和连字符。\n' >&2
    done
}

add_vless_ws_node() {
    [ -f "$BIN_FILE" ] || { printf '请先安装 Sing-box！\n' >&2; return 1; }
    ensure_config || return 1
    printf '\n  VLESS + WebSocket（无 TLS 直连）\n'
    local port host path random uuid tag name candidate link yn
    port=$(read_valid_port 'TCP 监听端口 [默认 10080]: ' 10080 1) || return 1
    random=$("$BIN_FILE" generate rand 8 --hex) || return 1
    [[ "$random" =~ ^[0-9a-f]{16}$ ]] || return 1
    path=$(read_vless_ws_path "WebSocket 路径 [默认 /ws-$random]: " "/ws-$random") || return 1
    name=$(read_node_name) || return 1
    uuid=$(read_vless_ws_uuid 'UUID [留空随机生成]: ') || return 1
    [ -n "$uuid" ] || return 1
    tag="vless-ws-direct-$port"
    candidate=$(jq --argjson port "$port" --arg uuid "$uuid" --arg path "$path" --arg tag "$tag" '
        if any(.inbounds[]?; .tag == $tag) then error("入站标识已存在")
        else .inbounds += [{type:"vless", tag:$tag, listen:"::", listen_port:$port,
            users:[{uuid:$uuid}], transport:{type:"ws", path:$path}}] end
    ' "$CONFIG_FILE") || return 1
    read -rp '保存入站、重启 Sing-box 并尝试放行该 TCP 端口？[y/N]: ' yn || return 0
    [[ "$yn" =~ ^[Yy]$ ]] || return 0

    apply_config_and_restart "$candidate" || return 1
    save_node_name "$tag" "$name" || printf '节点已创建，但备注保存失败。\n' >&2
    report_firewall_port "$port" tcp
    host=$(format_url_host "$(get_public_ip)")
    if [ "$host" = 127.0.0.1 ]; then printf '  未识别到公网 IP，请将链接地址换成服务器公网 IP 或域名。\n'; fi
    link=$(vless_ws_link "$uuid" "$host" "$port" "$path" "$tag") || return 1
    printf '  分享链接: %s\n' "$link"
    if command -v qrencode &>/dev/null; then
        read -rp '  是否显示二维码？[y/N]: ' yn || return 0
        if [[ "$yn" =~ ^[Yy]$ ]]; then qrencode -t ANSIUTF8 "$link"; fi
    fi
}

vmess_ws_link() {
    local uuid="$1" host="$2" port="$3" path="$4" display
    display=$(node_display_name "$5") || return 1
    jq -nr --arg uuid "$uuid" --arg host "$host" --arg port "$port" --arg path "$path" --arg name "$display" '
        "vmess://" + ({v:"2",ps:$name,add:$host,port:$port,id:$uuid,aid:"0",scy:"auto",
        net:"ws",type:"none",host:"",path:$path,tls:""} | tojson | @base64)'
}

add_vmess_ws_node() {
    [ -x "$BIN_FILE" ] || { printf '请先安装 Sing-box！\n' >&2; return 1; }
    ensure_config || return 1
    printf '\n  VMess AEAD + WebSocket（无 TLS 直连）\n'
    local port host path uuid tag name candidate link yn
    port=$(read_valid_port 'TCP 监听端口 [默认 15949]: ' 15949 1) || return 1
    path=$(read_vless_ws_path 'WebSocket 路径 [默认 /api/v1/stream]: ' /api/v1/stream) || return 1
    name=$(read_node_name) || return 1
    uuid=$(read_vless_ws_uuid 'UUID [留空随机生成]: ') || return 1
    [ -n "$uuid" ] || return 1
    tag="vmess-ws-direct-$port"
    candidate=$(jq --argjson port "$port" --arg uuid "$uuid" --arg path "$path" --arg tag "$tag" '
        if any(.inbounds[]?; .tag == $tag) then error("入站标识已存在")
        else .inbounds += [{type:"vmess",tag:$tag,listen:"::",listen_port:$port,
            users:[{name:"default",uuid:$uuid,alterId:0}],transport:{type:"ws",path:$path}}] end
    ' "$CONFIG_FILE") || return 1
    read -rp '保存入站、重启 Sing-box 并尝试放行该 TCP 端口？[y/N]: ' yn || return 0
    [[ "$yn" =~ ^[Yy]$ ]] || return 0
    apply_config_and_restart "$candidate" || return 1
    save_node_name "$tag" "$name" || printf '节点已创建，但备注保存失败。\n' >&2
    report_firewall_port "$port" tcp
    host=$(get_public_ip)
    if [ -z "$host" ] || [ "$host" = 127.0.0.1 ]; then
        printf '  节点已创建；未识别到公网 IP，请用实际入口地址，或稍后在选项 1 查看链接。\n'
        return 0
    fi
    link=$(vmess_ws_link "$uuid" "$host" "$port" "$path" "$tag") || return 1
    printf '  分享链接: %s\n' "$link"
    if command -v qrencode &>/dev/null; then
        read -rp '  是否显示二维码？[y/N]: ' yn || return 0
        if [[ "$yn" =~ ^[Yy]$ ]]; then qrencode -t ANSIUTF8 "$link"; fi
    fi
}

edit_node() {
    ensure_config || return 1
    local idx kind node old_port port network=tcp count user=0 choice key='' value='' old_value
    local path='' old_path sni='' sid='' method updated candidate yn
    idx=$(prompt_delete_index '要编辑的节点' node) || return 1
    [ -n "$idx" ] || return 0
    kind=$(inbound_node_type "$idx")
    node=$(jq -ce --argjson i "$idx" '.inbounds[$i]' "$CONFIG_FILE") || return 1
    old_port=$(jq -r '.listen_port // 0' <<< "$node") || return 1
    while true; do
        port=$(read_valid_port "  监听端口 [留空保留 $old_port]: " "$old_port" 0) || return 1
        if [[ "$port" == "$old_port" ]] || ! port_in_use "$port"; then break; fi
        printf '  端口 %s 已被占用。\n' "$port" >&2
    done

    case "$kind" in
        vless|vmess) key=uuid ;;
        anytls) key=password ;;
        ss2022)
            case "$(jq -r '.network // ""' <<< "$node")" in
                tcp) network=tcp ;;
                udp) network=udp ;;
                *) network=tcp,udp ;;
            esac
            method=$(jq -r '.method' <<< "$node") || return 1
            while true; do
                read -rsp "  新 SS2022 密钥（$method）[留空保留]: " value || return 1
                printf '\n'
                [ -z "$value" ] && break
                case "$method" in
                    2022-blake3-aes-128-gcm) [[ "$value" =~ ^[A-Za-z0-9+/]{22}==$ ]] && break ;;
                    2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305) [[ "$value" =~ ^[A-Za-z0-9+/]{43}=$ ]] && break ;;
                    *) printf '  此加密方式的密钥请通过配置文件维护。\n' >&2; return 1 ;;
                esac
                printf '  密钥长度或 Base64 格式不正确。\n' >&2
            done ;;
        *) return 1 ;;
    esac
    if [ -n "$key" ]; then
        count=$(jq -r '(.users // []) | length' <<< "$node") || return 1
        if (( count > 1 )); then
            printf '  此节点有 %s 个用户，按配置中的顺序编号。\n' "$count"
            while true; do
                read -rp "  编辑哪个用户 [1-$count，回车跳过凭据]: " choice || return 1
                if [ -z "$choice" ]; then key=''; break; fi
                if [[ "$choice" =~ ^[1-9][0-9]*$ && ${#choice} -le ${#count} && choice -le count ]]; then
                    user=$((choice-1)); break
                fi
                printf '  无效的用户序号。\n' >&2
            done
        elif (( count == 0 )); then
            key=''
        fi
        if [[ "$key" == uuid ]]; then
            old_value=$(jq -r --argjson u "$user" '.users[$u].uuid // ""' <<< "$node") || return 1
            value=$(read_vless_ws_uuid '新 UUID [留空保留]: ' "$old_value") || return 1
        elif [[ "$key" == password ]]; then
            while true; do
                read -rsp '  新 AnyTLS 密码 [留空保留]: ' value || return 1
                printf '\n'
                [[ -z "$value" || "$value" =~ ^[A-Za-z0-9._~-]{1,128}$ ]] && break
                printf '  密码请使用 1–128 个字母、数字或 . _ ~ -。\n' >&2
            done
        fi
    fi
    if jq -e '.transport.type == "ws"' <<< "$node" >/dev/null; then
        old_path=$(jq -r '.transport.path // "/"' <<< "$node") || return 1
        path=$(read_vless_ws_path "新 WebSocket 路径 [留空保留 $old_path]: " "$old_path") || return 1
        if [[ "$path" == "$old_path" ]]; then path=''; fi
    fi
    if jq -e '.tls.reality.enabled == true' <<< "$node" >/dev/null; then
        while true; do
            read -rp '  新 REALITY SNI [留空保留]: ' sni || return 1
            [[ -z "$sni" || ( ${#sni} -le 253 && "$sni" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ) ]] && break
            printf '  请输入域名，不含协议、端口或路径。\n' >&2
        done
        while true; do
            read -rp '  新 Short ID [首项，留空保留]: ' sid || return 1
            [[ -z "$sid" || "$sid" =~ ^([A-Fa-f0-9]{2}){1,8}$ ]] && break
            printf '  Short ID 须为 2–16 个偶数长度的十六进制字符。\n' >&2
        done
    fi
    updated=$(jq -c --argjson port "$port" --argjson user "$user" --arg key "$key" --arg val "$value" \
        --arg type "$kind" --arg path "$path" --arg sni "$sni" --arg sid "${sid,,}" '
        .listen_port = $port |
        if $val == "" then . elif $type == "ss2022" then .password = $val
        elif $key != "" then .users[$user][$key] = $val else . end |
        if $path != "" then .transport.path = $path else . end |
        if $sni != "" then
            if .tls.reality.handshake.server == .tls.server_name then .tls.reality.handshake.server = $sni else . end |
            .tls.server_name = $sni
        else . end |
        if $sid != "" then .tls.reality.short_id[0] = $sid else . end
    ' <<< "$node") || return 1
    if [[ "$updated" == "$node" ]]; then printf '  未修改节点。\n'; return 0; fi
    read -rp '  保存并重启 Sing-box？旧链接可能失效。[y/N]: ' yn || return 0
    [[ "$yn" =~ ^[Yy]$ ]] || return 0
    if [[ "$port" != "$old_port" ]] && port_in_use "$port"; then
        printf '  端口 %s 已被占用，请重新选择。\n' "$port" >&2
        return 1
    fi
    candidate=$(jq --argjson i "$idx" --argjson old "$node" --argjson new "$updated" '
        if .inbounds[$i] != $old then error("节点已被其他操作修改，请重新进入菜单") else .inbounds[$i] = $new end
    ' "$CONFIG_FILE") || return 1
    apply_config_and_restart "$candidate" || return 1
    if [[ "$port" != "$old_port" ]]; then report_firewall_port "$port" "$network"; fi
    printf '  节点已更新；可在「查看节点链接 / 二维码」获取新链接。\n'
}

add_anytls_node() {
    [ ! -f "$BIN_FILE" ] && echo -e "${RED}请先安装 Sing-box！${PLAIN}" && return 1
    ensure_config || return 1
    if ! singbox_version_ge 1.12.0; then
        echo -e "${RED}当前核心不支持 AnyTLS（需要 sing-box >= 1.12.0）。${PLAIN}"
        echo -e "${YELLOW}请先到「系统管理 -> 安装 / 更新 Sing-box 核心」升级再来。${PLAIN}"
        return 1
    fi

    echo -e "\n  ${CYAN}▌ 添加 AnyTLS-Reality 节点${PLAIN}"
    local port
    port=$(read_valid_port "监听端口 [默认 8444]: " 8444 1) || return 1

    read -rp "伪装域名 SNI [默认 yahoo.com]: " sni || return 1
    sni=${sni:-yahoo.com}

    echo -e "${BLUE}正在生成密钥对与密码...${PLAIN}"
    local key_output private_key public_key password short_id
    key_output=$("$BIN_FILE" generate reality-keypair 2>/dev/null) || { echo -e "${RED}生成 Reality 密钥对失败！${PLAIN}" >&2; return 1; }
    private_key=$(echo "$key_output" | grep "PrivateKey" | awk '{print $2}' | tr -d '"')
    public_key=$(echo  "$key_output" | grep "PublicKey"  | awk '{print $2}' | tr -d '"')
    # 32 位十六进制：不含需要 URL 转义的字符，可直接拼进 anytls:// 分享链接
    password=$("$BIN_FILE" generate rand 16 --hex 2>/dev/null)
    short_id=$("$BIN_FILE" generate rand 8 --hex 2>/dev/null)
    if [[ -z "$private_key" || -z "$public_key" || -z "$password" || -z "$short_id" ]]; then
        echo -e "${RED}生成节点密钥或密码失败！${PLAIN}" >&2
        return 1
    fi

    local tag="anytls-reality-$port" name
    name=$(read_node_name) || return 1
    local temp_json
    temp_json=$(jq --argjson port "$port" --arg pw "$password" --arg pk "$private_key" \
                   --arg sni "$sni" --arg sid "$short_id" --arg tag "$tag" \
                   '.inbounds += [{
                       "type": "anytls", "tag": $tag, "listen": "::", "listen_port": $port,
                       "users": [{"password": $pw}],
                       "tls": {
                           "enabled": true, "server_name": $sni,
                           "reality": {
                               "enabled": true, "private_key": $pk, "short_id": [$sid],
                               "handshake": {"server": $sni, "server_port": 443}
                           }
                       }
                   }]' "$CONFIG_FILE") || return 1

    if apply_config_and_restart "$temp_json"; then
        save_reality_meta "$tag" "$public_key"
        save_node_name "$tag" "$name" || printf '节点已创建，但备注保存失败，可稍后重新设置。\n' >&2
        report_firewall_port "$port" tcp
        local ip host
        ip=$(get_public_ip)
        host=$(format_url_host "$ip")
        local link="anytls://$password@$host:$port/?security=reality&sni=$sni&fp=chrome&pbk=$public_key&sid=$short_id#$(node_link_fragment "$tag")"
        printf '节点备注   : %s\n' "$(node_display_name "$tag")"
        echo -e "  ${GREEN}节点配置已保存，服务已启动；防火墙结果见上方。${PLAIN}"
        declare -F ui_subrule >/dev/null && ui_subrule
        echo -e "  服务器 IP  : ${BLUE}$ip${PLAIN}"
        echo -e "  端口       : ${BLUE}$port${PLAIN}"
        echo -e "  密码       : ${BLUE}$password${PLAIN}"
        echo -e "  公钥 (PK)  : ${BLUE}$public_key${PLAIN}"
        echo -e "  ShortId    : ${BLUE}$short_id${PLAIN}"
        echo -e "  SNI        : ${BLUE}$sni${PLAIN}"
        echo -e "  分享链接   : ${YELLOW}$link${PLAIN}"
        declare -F ui_subrule >/dev/null && ui_subrule
        echo -e "${YELLOW}客户端要求：AnyTLS + Reality 需 sing-box 内核客户端（官方 sing-box /${PLAIN}"
        echo -e "${YELLOW}   Karing / Hiddify / v2rayN），或小火箭 Shadowrocket 2.2.65+（类型选 AnyTLS，${PLAIN}"
        echo -e "${YELLOW}   TLS 开启后填 SNI / 公钥 / 短 ID）；mihomo 不支持该组合。${PLAIN}"

        if command -v qrencode &>/dev/null; then
            read -rp "  是否显示二维码？[y/N]: " show_qr || return 0
            if [[ "$show_qr" =~ ^[Yy]$ ]]; then
                echo -e "  ${BLUE}二维码:${PLAIN}"
                qrencode -t ANSIUTF8 "$link"
            fi
        fi
    else
        return 1
    fi
}

# SIP002 要求 AEAD-2022 使用 URI 转义的明文 userinfo，而非整体 Base64。
ss2022_link() {
    local method="$1" password="$2" host="$3" port="$4" tag="$5" encoded
    encoded=$(jq -rn --arg p "$password" '$p | @uri') || return 1
    host=$(format_url_host "$host")
    printf 'ss://%s:%s@%s:%s#%s\n' "$method" "$encoded" "$host" "$port" "$(node_link_fragment "$tag")"
}

ss2022_count() {
    jq '[.inbounds[]? | select(.type == "shadowsocks" and ((.tag // "") | startswith("ss2022-")))] | length' "$CONFIG_FILE"
}

add_ss2022_node() {
    if [ ! -x "$BIN_FILE" ]; then
        printf '请先安装 Sing-box 核心。\n' >&2
        return 1
    fi
    ensure_config || return 1
    local port name tag password method=2022-blake3-aes-256-gcm temp_json ip link show_qr
    port=$(read_valid_port '监听端口 [默认 8388]: ' 8388 1) || return 0
    name=$(read_node_name) || return 1
    tag="ss2022-$port"
    password=$("$BIN_FILE" generate rand 32 --base64) || return 1
    if ! [[ "$password" =~ ^[A-Za-z0-9+/]{43}=$ ]]; then
        printf '生成 SS2022 密钥失败。\n' >&2
        return 1
    fi
    temp_json=$(jq --argjson port "$port" --arg tag "$tag" --arg method "$method" \
        --arg pw "$password" '.inbounds += [{type:"shadowsocks",tag:$tag,listen:"::",listen_port:$port,method:$method,password:$pw}]' "$CONFIG_FILE") || return 1
    apply_config_and_restart "$temp_json" || return 1
    save_node_name "$tag" "$name" || printf '节点已保存，但备注保存失败。\n' >&2
    report_firewall_port "$port" tcp,udp
    ip=$(get_public_ip)
    if [[ "$ip" == 127.0.0.1 || -z "$ip" ]]; then
        printf '节点已保存；未获取到公网 IP，请稍后在节点管理中查看链接。\n'
        return 0
    fi
    link=$(ss2022_link "$method" "$password" "$ip" "$port" "$tag") || return 1
    printf 'SS2022 | %s | 端口: %s\n分享链接: %s\n' "$(node_display_name "$tag")" "$port" "$link"
    if command -v qrencode &>/dev/null; then
        read -rp '  显示二维码？[y/N]: ' show_qr || return 0
        [[ "$show_qr" =~ ^[Yy]$ ]] && qrencode -t ANSIUTF8 "$link"
    fi
    return 0
}

view_node_links() {
    ensure_config || return 1
    local ip host
    ip=$(get_public_ip)
    host=$(format_url_host "$ip")
    echo -e "\n  ${CYAN}▌ 节点分享链接${PLAIN}"
    echo -e "  ${BLUE}服务器 IP: $ip${PLAIN}"
    declare -F ui_subrule >/dev/null && ui_subrule

    local records
    records=$(jq -r '
      def rows(kind):
        .inbounds[]? | select(
          if kind == "ss2022" then (.type == "shadowsocks" and ((.tag // "") | startswith("ss2022-")))
          elif kind == "vless-ws" then (.type == "vless" and .transport.type == "ws")
          elif kind == "vmess-ws" then (.type == "vmess" and .transport.type == "ws" and
            (.tag // "" | test("^vmess-ws-direct-[0-9]+$")) and .tls.enabled != true and
            (.users | length) == 1 and (.users[0].alterId // 0) == 0)
          elif kind == "vless" then (.type == "vless" and .transport.type != "ws")
          else .type == kind end
        ) | [
          kind,
          (.tag // ""),
          ((.listen_port // "") | tostring),
          (if kind == "vless" or kind == "vless-ws" or kind == "vmess-ws" then (.users[0].uuid // "")
           elif kind == "anytls" then (.users[0].password // "")
           else (.method // "") end),
          (if kind == "ss2022" then (.password // "")
           elif kind == "vless-ws" or kind == "vmess-ws" then (.transport.path // "/")
           else (.tls.server_name // "") end),
          (if kind == "ss2022" or kind == "vmess-ws" then ""
           elif kind == "vless-ws" then (if .tls.enabled == true then "tls" else "none" end)
           else (.tls.reality.short_id[0] // "") end)
        ] | join("\u001f");
      (rows("vless"), rows("vless-ws"), rows("anytls"), rows("ss2022"), rows("vmess-ws"))
    ' "$CONFIG_FILE" 2>/dev/null) || return 1

    if [ -z "$records" ]; then
        echo -e "${YELLOW}当前没有可分享的节点。${PLAIN}"
        return
    fi

    local links=() tags=() idx=0
    local kind tag port f4 f5 f6 display pbk link
    while IFS=$'\x1f' read -r kind tag port f4 f5 f6; do
        [ -n "$kind" ] || continue
        display=$(node_display_name "$tag")
        if [[ "$kind" == vless || "$kind" == anytls ]]; then
            if ! pbk=$(get_reality_pubkey "$tag" "$kind"); then
                printf '  %s：无法取得 REALITY 公钥，已跳过分享链接。请检查 OpenSSL 和节点配置。\n' "$display" >&2
                continue
            fi
        fi
        case "$kind" in
            vless)
                idx=$((idx+1))
                link="vless://$f4@$host:$port?encryption=none&flow=xtls-rprx-vision&security=reality&sni=$f5&fp=chrome&pbk=$pbk&sid=$f6&type=tcp#$(node_link_fragment "$tag")"
                links+=("$link")
                tags+=("$display")
                printf '  [%s] VLESS-Reality | %s | 端口: %s\n' "$idx" "$display" "$port"
                echo -e "      SNI : $f5  |  ShortId: $f6"
                echo -e "      公钥: ${pbk:-未记录}"
                echo -e "      链接: ${YELLOW}$link${PLAIN}"
                declare -F ui_subrule >/dev/null && ui_subrule
                ;;
            vless-ws)
                if ! [[ "$tag" =~ ^vless-ws-direct-[0-9]+$ && "$f6" == none ]]; then
                    printf '  VLESS-WS | %s | 非面板创建的无 TLS 直连节点，跳过链接生成。\n' "$display"
                    continue
                fi
                link=$(vless_ws_link "$f4" "$host" "$port" "$f5" "$tag") || continue
                idx=$((idx+1))
                links+=("$link")
                tags+=("$display")
                printf '  [%s] VLESS-WS（无 TLS）| %s | 端口: %s | 路径: %s\n' "$idx" "$display" "$port" "$f5"
                printf '      链接: %s\n' "$link"
                declare -F ui_subrule >/dev/null && ui_subrule
                ;;
            vmess-ws)
                link=$(vmess_ws_link "$f4" "$ip" "$port" "$f5" "$tag") || continue
                idx=$((idx+1))
                links+=("$link")
                tags+=("$display")
                printf '  [%s] VMess-WS（无 TLS）| %s | 端口: %s | 路径: %s\n      链接: %s\n' "$idx" "$display" "$port" "$f5" "$link"
                declare -F ui_subrule >/dev/null && ui_subrule
                ;;
            anytls)
                idx=$((idx+1))
                link="anytls://$f4@$host:$port/?security=reality&sni=$f5&fp=chrome&pbk=$pbk&sid=$f6#$(node_link_fragment "$tag")"
                links+=("$link")
                tags+=("$display")
                printf '  [%s] AnyTLS-Reality | %s | 端口: %s\n' "$idx" "$display" "$port"
                echo -e "      SNI : $f5  |  ShortId: $f6"
                echo -e "      公钥: ${pbk:-未记录}"
                echo -e "      密码: $f4"
                echo -e "      链接: ${YELLOW}$link${PLAIN}"
                declare -F ui_subrule >/dev/null && ui_subrule
                ;;
            ss2022)
                link=$(ss2022_link "$f4" "$f5" "$ip" "$port" "$tag") || continue
                links+=("$link")
                tags+=("$display")
                idx=$((idx+1))
                printf '  [%s] SS2022 | %s | 端口: %s\n      链接: %s\n' "$idx" "$display" "$port" "$link"
                declare -F ui_subrule >/dev/null && ui_subrule
                ;;
        esac
    done <<< "$records"

    if command -v qrencode &>/dev/null && [ "${#links[@]}" -gt 0 ]; then
        read -rp "  输入要显示二维码的序号 (0 或回车跳过): " qr_idx || return 0
        if [[ "$qr_idx" =~ ^[0-9]+$ ]] && [ "$qr_idx" -ge 1 ] && [ "$qr_idx" -le "${#links[@]}" ]; then
            local ridx=$((qr_idx - 1))
            printf '  二维码 [%s]:\n' "${tags[$ridx]}"
            qrencode -t ANSIUTF8 "${links[$ridx]}"
        fi
    fi
}

delete_node() {
    ensure_config || return 1
    local real_idx del_tag del_display yn
    real_idx=$(prompt_delete_index "要删除的节点" node)
    [ -z "$real_idx" ] && return 0

    del_tag=$(inbound_field "$real_idx" "tag")
    del_display=$(node_display_name "$del_tag")
    read -rp "  确认删除节点 [${del_display}]？[y/N]: " yn || return 0
    if ! [[ "$yn" =~ ^[Yy]$ ]]; then
        printf '  %b已取消。%b\n' "$YELLOW" "$PLAIN"
        return 0
    fi

    local temp_json
    temp_json=$(jq --argjson i "$real_idx" --arg tag "$del_tag" '
        .inbounds |= (.[:$i] + .[$i+1:]) |
        if .route.rules then
            .route.rules |= [.[] | select((.inbound? // []) | (if type == "array" then index($tag) == null else . != $tag end))]
        else . end
    ' "$CONFIG_FILE") || return 1

    if apply_config_and_restart "$temp_json"; then
        remove_reality_meta "$del_tag"
        if [ -e "$NODE_NAMES_META" ]; then
            save_node_name "$del_tag" "" || printf '节点已删除，但旧备注清理失败。\n' >&2
        fi
        echo -e "  ${GREEN}节点 [${del_display}] 已删除。${PLAIN}"
    fi
}

# ==================== 端口转发 ====================
add_port_forward() {
    [ ! -f "$BIN_FILE" ] && echo -e "${RED}请先安装 Sing-box！${PLAIN}" && return 1
    ensure_config || return 1

    echo -e "\n  ${CYAN}▌ 添加 TCP/UDP 端口转发${PLAIN}"
    local local_port remote_ip remote_port
    local_port=$(read_valid_port "本机监听端口: " "" 1) || return 1
    read -rp "目标远程 IP: " remote_ip || return 1
    [[ -z "$remote_ip" ]] && echo -e "${RED}IP 不能为空！${PLAIN}" && return 1
    remote_port=$(read_valid_port "目标远程端口: " "" 0) || return 1

    local tag="forward-$local_port-to-$remote_port"

    local temp_json
    temp_json=$(jq --argjson lport "$local_port" --arg rip "$remote_ip" \
                   --argjson rport "$remote_port" --arg tag "$tag" \
                   '.inbounds += [{
                       "type": "direct", "tag": $tag, "listen": "::",
                       "listen_port": $lport,
                       "override_address": $rip, "override_port": $rport
                   }] |
                    .route = (.route // {}) |
                    .route.rules = ((.route.rules // []) + [{"inbound": [$tag], "outbound": "direct"}])' \
                   "$CONFIG_FILE") || return 1

    if apply_config_and_restart "$temp_json"; then
        report_firewall_port "$local_port" tcp,udp
        echo -e "${GREEN}转发成功：本机 [${local_port}] -> ${remote_ip}:${remote_port}${PLAIN}"
    fi
}

view_port_forwards() {
    ensure_config || return 1
    echo -e "\n  ${CYAN}▌ 端口转发列表${PLAIN}"
    ui_subrule

    local total
    total=$(count_by_type "direct")
    if [ "$total" -eq 0 ]; then
        echo -e "  ${YELLOW}当前没有端口转发。${PLAIN}"
        return
    fi

    local i=0 idx=0 total_all
    total_all=$(inbound_count)
    while [ $i -lt "$total_all" ]; do
        local t
        t=$(inbound_field "$i" "type")
        if [ "$t" == "direct" ]; then
            idx=$((idx+1))
            local lp rip rp tag
            tag=$(inbound_field "$i" "tag")
            lp=$(inbound_field  "$i" "listen_port")
            rip=$(inbound_field "$i" "override_address")
            rp=$(inbound_field  "$i" "override_port")
            printf '    %b%2s)%b 监听 %b%s%b -> %s:%s  %b(%s)%b\n' "$GREEN" "$idx" "$PLAIN" "$BLUE" "$lp" "$PLAIN" "$rip" "$rp" "$DIM" "$tag" "$PLAIN"
        fi
        i=$((i+1))
    done
    ui_subrule
}

delete_port_forward() {
    ensure_config || return 1
    local total
    total=$(count_by_type "direct")
    if [ "$total" -eq 0 ]; then
        echo -e "  ${YELLOW}当前没有端口转发。${PLAIN}"; return
    fi

    local real_idx del_tag yn
    real_idx=$(prompt_delete_index "要删除的端口转发" "direct")
    [ -z "$real_idx" ] && return 0

    del_tag=$(inbound_field "$real_idx" "tag")
    read -rp "  确认删除转发 [${del_tag}]？[y/N]: " yn || return 0
    if ! [[ "$yn" =~ ^[Yy]$ ]]; then
        printf '  %b已取消。%b\n' "$YELLOW" "$PLAIN"
        return 0
    fi

    local temp_json
    temp_json=$(jq --argjson i "$real_idx" --arg tag "$del_tag" '
                   .inbounds |= (.[:$i] + .[$i+1:]) |
                   if .route.rules then
                       .route.rules |= [.[] | select((.inbound? // []) | (if type == "array" then index($tag) == null else . != $tag end))]
                   else . end' \
                   "$CONFIG_FILE") || return 1

    if apply_config_and_restart "$temp_json"; then
        echo -e "  ${GREEN}转发 [${del_tag}] 已删除。${PLAIN}"
    fi
}

# ==================== 配置诊断与回滚 ====================
diagnose_config() {
    local c cc
    while true; do
        local cfg_stat="${RED}不存在${PLAIN}"
        if [ -f "$CONFIG_FILE" ]; then
            local size
            size=$(wc -c < "$CONFIG_FILE" 2>/dev/null)
            if jq empty "$CONFIG_FILE" 2>/dev/null; then
                cfg_stat="${GREEN}有效${PLAIN}（${size}B · 入站 $(inbound_count)）"
            else
                cfg_stat="${RED}JSON 语法错误${PLAIN}（${size}B）"
            fi
        fi
        menu_header "配置管理与回滚" "$CONFIG_FILE" "$cfg_stat"
        ui_kv "入站明细" "VLESS $(count_by_type vless) · AnyTLS $(count_by_type anytls) · SS2022 $(ss2022_count 2>/dev/null || echo 0) · 转发 $(count_by_type direct)"
        ui_kv "上次备份" "$([ -f "${CONFIG_FILE}.bak" ] && echo "${GREEN}可用（上一版有效配置）${PLAIN}" || echo "${YELLOW}暂无备份${PLAIN}")"
        menu_section "查看与编辑"
        menu_option 1 "查看原始 JSON 配置"
        menu_option 2 "查看 Reality 公钥元数据"
        menu_option 3 "手动编辑并校验配置"
        menu_section "恢复与重置"
        menu_option 4 "回滚到上次有效备份"
        menu_option 5 "重置为空配置（自动备份旧文件）"
        menu_back
        read_menu_choice "请选择 [0-5]" || return 0
        c="$REPLY"
        case "$c" in
            "") continue ;;
            1) ui_title "原始 JSON ($CONFIG_FILE)"; cat "$CONFIG_FILE" 2>/dev/null; pause ;;
            2) ui_title "Reality 元数据"; [ -f "$REALITY_META" ] && cat "$REALITY_META" || echo -e "  ${YELLOW}无${PLAIN}"; pause ;;
            3) if [ ! -x "$BIN_FILE" ]; then
                   echo -e "  ${RED}请先安装 Sing-box 核心！${PLAIN}"
               else
                   local editor="vi" edit_tmp edited_json
                   command -v nano &>/dev/null && editor="nano"
                   ensure_config || return 1
                   if edit_tmp=$(mktemp "${CONFIG_FILE%/*}/.sb-edit.XXXXXX") && install -m 600 "$CONFIG_FILE" "$edit_tmp"; then
                       "$editor" "$edit_tmp"
                       if cmp -s "$CONFIG_FILE" "$edit_tmp"; then
                           rm -f -- "$edit_tmp"
                           echo -e "  ${YELLOW}配置未改动。${PLAIN}"
                       elif ! jq empty "$edit_tmp" 2>/dev/null; then
                           rm -f -- "$edit_tmp"
                           echo -e "  ${RED}JSON 语法错误，已放弃更改，原配置未改动。${PLAIN}"
                       else
                           edited_json=$(cat "$edit_tmp")
                           rm -f -- "$edit_tmp"
                           if apply_config_and_restart "$edited_json"; then
                               echo -e "  ${GREEN}配置校验通过，已保存并重启服务。${PLAIN}"
                           fi
                       fi
                   else
                       rm -f -- "${edit_tmp:-}"
                       echo -e "  ${RED}准备临时编辑文件失败。${PLAIN}"
                   fi
               fi
               pause ;;
            4) read -rp "  确定要回滚到上次有效备份吗？[y/N]: " cc || continue
               if [[ "$cc" =~ ^[Yy]$ ]]; then
                   rollback_config
                   pause
               fi ;;
            5) read -rp "  是否备份并重置为空配置？[y/N]: " cc || continue
               if [[ "$cc" =~ ^[Yy]$ ]]; then
                   cp "$CONFIG_FILE" "${CONFIG_FILE}.broken.$(date +%s)" 2>/dev/null
                   rm -f "$CONFIG_FILE"
                   ensure_config || return 1
                   echo -e "  ${GREEN}已重置（旧文件已备份）${PLAIN}"
                   pause
               fi ;;
            0) return ;;
            *) menu_invalid ;;
        esac
    done
}

# ==================== 子菜单 ====================
menu_system() {
    local c
    while true; do
        menu_header "服务与核心管理" "Sing-box 核心、服务运行与日志" "$(get_singbox_status)"
        menu_section "核心与服务"
        menu_option 1 "安装 / 更新 Sing-box 核心"
        menu_option 2 "启动服务"
        menu_option 3 "停止服务"
        menu_option 4 "重启服务"
        menu_section "运行诊断"
        menu_option 5 "查看服务状态"
        menu_option 6 "查看运行日志"
        menu_option 7 "配置管理与回滚（查看 / 编辑 / 备份）"
        menu_section "卸载（危险操作）"
        menu_option 8 "卸载 Sing-box（保留 sb 面板）"
        menu_option 9 "彻底卸载（核心、配置与 sb 面板）"
        menu_back
        read_menu_choice "请选择 [0-9]" || return 0
        c="$REPLY"
        case "$c" in
            "") continue ;;
            1) install_singbox; pause ;;
            2) start_service; pause ;;
            3) svc_stop && echo -e "  ${YELLOW}已停止${PLAIN}"; pause ;;
            4) restart_service; pause ;;
            5) show_service_status; pause ;;
            6) view_logs; pause ;;
            7) diagnose_config ;;
            8) uninstall_singbox; pause ;;
            9) uninstall_singbox full; pause ;;
            0) return ;;
            *) menu_invalid ;;
        esac
    done
}

menu_nodes() {
    local c
    while true; do
        menu_header "节点管理" "VLESS / AnyTLS / SS2022 / VMess-WS" "$(nodes_summary_line)"
        menu_section "日常操作"
        menu_option 1 "查看节点链接 / 二维码"
        menu_option 2 "修改节点备注（无需重启）"
        menu_option 3 "删除节点"
        menu_section "添加节点"
        menu_option 4 "添加 VLESS-Reality 节点"
        menu_option 5 "添加 AnyTLS-Reality 节点"
        menu_option 6 "添加 Shadowsocks 2022 节点"
        menu_option 7 "添加 VLESS + WS 节点（无 TLS 直连）"
        menu_option 9 "添加 VMess AEAD + WS 节点（无 TLS 直连）"
        menu_section "节点维护"
        menu_option 8 "编辑节点配置（所有类型）"
        menu_back
        read_menu_choice "请选择 [0-9]" || return 0
        c="$REPLY"
        case "$c" in
            "") continue ;;
            1) view_node_links; pause ;;
            2) rename_node; pause ;;
            3) delete_node; pause ;;
            4) add_reality_node; pause ;;
            5) add_anytls_node; pause ;;
            6) add_ss2022_node; pause ;;
            7) add_vless_ws_node; pause ;;
            8) edit_node; pause ;;
            9) add_vmess_ws_node; pause ;;
            0) return ;;
            *) menu_invalid ;;
        esac
    done
}

menu_forward() {
    local c fw_count fw_stat
    while true; do
        fw_count=$(count_by_type direct)
        if [ "$fw_count" -gt 0 ]; then
            fw_stat="${GREEN}共 ${fw_count} 条转发规则${PLAIN}"
        else
            fw_stat="${YELLOW}暂无转发规则${PLAIN}"
        fi
        menu_header "端口转发" "TCP / UDP 端口转发规则" "$fw_stat"
        menu_section "转发操作"
        menu_option 1 "查看转发规则"
        menu_option 2 "添加端口转发"
        menu_option 3 "删除转发规则"
        menu_back
        read_menu_choice "请选择 [0-3]" || return 0
        c="$REPLY"
        case "$c" in
            "") continue ;;
            1) view_port_forwards; pause ;;
            2) add_port_forward; pause ;;
            3) delete_port_forward; pause ;;
            0) return ;;
            *) menu_invalid ;;
        esac
    done
}

# ==================== 实用小工具 ====================
# 参考 VPSBox (github.com/vmenzo/VPSBox) 的工具集思路：流媒体检测 / DNS / 防火墙

_UA="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0 Safari/537.36"

# ---------- 流媒体解锁检测（本机出口）----------
media_check_quick() {
    echo -e "\n  ${CYAN}▌ 流媒体解锁检测（本机直连出口）${PLAIN}"
    echo -e "  ${BLUE}检测中，请稍候...${PLAIN}"

    # 出口 IP / 地区
    local geo ip country org
    geo=$(curl -s --max-time 10 https://ipinfo.io/json 2>/dev/null)
    ip=$(jq -r '.ip // "?"' <<<"$geo" 2>/dev/null)
    country=$(jq -r '.country // "?"' <<<"$geo" 2>/dev/null)
    org=$(jq -r '.org // "?"' <<<"$geo" 2>/dev/null)
    ui_subrule
    echo -e "  出口 IP : ${BLUE}${ip}${PLAIN}   地区: ${BLUE}${country}${PLAIN}"
    echo -e "  ISP     : ${org}"
    ui_subrule

    # ChatGPT / OpenAI
    local loc comp gpt
    loc=$(curl -s --max-time 10 "https://chat.openai.com/cdn-cgi/trace" 2>/dev/null | sed -n 's/^loc=\([A-Za-z]*\).*/\1/p' | head -1)
    comp=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" "https://api.openai.com/compliance/cookie_requirements" -H "authorization: Bearer x" 2>/dev/null)
    if [[ -n "$loc" && "$comp" == "200" ]]; then
        gpt="${GREEN}可用${PLAIN} (地区: $loc)"
    elif [[ -n "$loc" ]]; then
        gpt="${YELLOW}网页可访问但 App/API 受限${PLAIN} (地区: $loc)"
    else
        gpt="${RED}不可用/超时${PLAIN}"
    fi
    printf ' %-12s: %b\n' "ChatGPT" "$gpt"

    # YouTube Premium 地区
    local yt ytc
    ytc=$(curl -s --max-time 12 -A "$_UA" -H "Accept-Language: en-US" "https://www.youtube.com/premium" 2>/dev/null | sed -n 's/.*"GL":"\([A-Z][A-Z]\)".*/\1/p' | head -1)
    if [[ -n "$ytc" ]]; then yt="${GREEN}可用${PLAIN} (地区: $ytc)"; else yt="${RED}不可用/超时${PLAIN}"; fi
    printf ' %-12s: %b\n' "YouTube" "$yt"

    # Netflix：非自制剧 81280792  200=完整解锁 / 404=仅自制剧 / 其它=不可用
    local nf nfc
    nfc=$(curl -sL --max-time 12 -A "$_UA" -o /dev/null -w "%{http_code}" "https://www.netflix.com/title/81280792" 2>/dev/null)
    case "$nfc" in
        200) nf="${GREEN}完整解锁${PLAIN}" ;;
        404) nf="${YELLOW}仅自制剧${PLAIN}" ;;
        *)   nf="${RED}不可用 (http=$nfc)${PLAIN}" ;;
    esac
    printf ' %-12s: %b\n' "Netflix" "$nf"

    # Disney+
    local dp dpc
    dpc=$(curl -s --max-time 12 -A "$_UA" -o /dev/null -w "%{http_code}" "https://www.disneyplus.com/" 2>/dev/null)
    if [[ "$dpc" == "200" ]]; then dp="${GREEN}可访问${PLAIN}"; else dp="${RED}不可用 (http=$dpc)${PLAIN}"; fi
    printf ' %-12s: %b\n' "Disney+" "$dp"

    # TikTok 地区
    local tt ttc
    ttc=$(curl -s --max-time 12 -A "$_UA" "https://www.tiktok.com/" 2>/dev/null | sed -n 's/.*"region":"\([A-Z][A-Z]\)".*/\1/p' | head -1)
    if [[ -n "$ttc" ]]; then tt="${GREEN}可用${PLAIN} (地区: $ttc)"; else tt="${YELLOW}未获取到地区${PLAIN}"; fi
    printf '  %-10s: %b\n' "TikTok" "$tt"
    ui_subrule
    echo -e "  ${YELLOW}提示：此结果为服务器本机直连出口。可在「WARP / SOCKS5 / SS 出口与分流」为节点流量设置规则。${PLAIN}"
}

media_check_full() {
    local c rc tmp
    echo -e "\n  ${CYAN}▌ IP 质量与流媒体解锁体检（xykt/IPQuality 交互界面）${PLAIN}"
    echo "涵盖 IP 基础信息、风控评分、常见流媒体 / AI 解锁、邮局连通性与黑名单检测。"
    echo -e "${YELLOW}将以 root 权限下载并运行外部脚本，需能访问 GitHub / Check.Place；缺少依赖时脚本可能提示安装系统包。${PLAIN}"
    read -rp "继续？[y/N]: " c || return 0
    [[ "$c" =~ ^[Yy]$ ]] || return 0
    (
        exec 200>&-
        tmp=$(mktemp -d) || exit 1
        trap 'rm -rf -- "$tmp"' EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM
        if ! curl --proto '=https' --proto-redir '=https' -fSL \
            --connect-timeout 15 --max-time 120 --retry 2 \
            https://raw.githubusercontent.com/xykt/IPQuality/main/ip.sh -o "$tmp/ip.sh"; then
            echo -e "${RED}检测脚本下载失败，未执行。${PLAIN}" >&2
            exit 1
        fi
        if [[ ! -s "$tmp/ip.sh" ]] || ! bash -n "$tmp/ip.sh"; then
            echo -e "${RED}检测脚本内容为空或语法检查失败，未执行。${PLAIN}" >&2
            exit 1
        fi
        bash "$tmp/ip.sh" -M
    )
    rc=$?
    if (( rc != 0 )); then
        echo -e "${YELLOW}IP 质量体检脚本未正常完成（退出码 ${rc}），已返回面板。${PLAIN}"
    fi
    return "$rc"
}

# 基于 BestTrace.sh v5.0（https://besttrace.sh/，https://bwg.net）改造。
# 保留逐项分析与最终汇总；双栈共享识别逻辑，不按目标运营商臆测线路。
besttrace_analyze_route() {
    local log_content="$1" clean_content asns
    local result="未识别（ASN 信息不足）"
    clean_content=$(printf '%s\n' "$log_content" | sed 's/\x1b\[[0-9;]*m//g')
    # 只分析实际跳点，避免 API 提示、地图链接和目标名称造成误判。
    clean_content=$(printf '%s\n' "$clean_content" | grep -E '^[[:space:]]*[0-9]+[[:space:]]' || :)
    asns=$(printf '%s\n' "$clean_content" | awk '{for (i=3;i<=NF;i++) if ($i ~ /^AS[0-9]+$/) printf "%s ", $i}')
    if [[ "$asns" =~ (^|[[:space:]])AS4809([[:space:]]|$) ]]; then
        result='电信 CN2（AS4809；GIA/GT 未判定）'
    elif [[ "$clean_content" =~ (^|$'\n')[[:space:]]*[0-9]+[[:space:]]+59\.43\.[0-9]+\.[0-9]+([[:space:]]|$) ]]; then
        result='电信 CN2 特征（59.43 跳点；GIA/GT 未判定）'
    elif [[ "$asns" =~ (^|[[:space:]])AS(9929|10099)([[:space:]]|$) ]]; then
        result="联通 9929 / A 网（AS9929/AS10099）"
    elif [[ "$asns" =~ (^|[[:space:]])AS58807([[:space:]]|$) ]]; then
        result="移动 CMIN2（AS58807）"
    elif [[ "$asns" =~ (^|[[:space:]])AS4837([[:space:]]|$) ]]; then
        result="联通 4837（169 骨干）"
    elif [[ "$asns" =~ (^|[[:space:]])AS58453([[:space:]]|$) ]]; then
        result="移动 CMI（AS58453）"
    elif [[ "$asns" =~ (^|[[:space:]])AS9808([[:space:]]|$) ]]; then
        result="移动骨干（AS9808；未见 CMI/CMIN2 特征）"
    elif [[ "$asns" =~ (^|[[:space:]])AS4134([[:space:]]|$) ]]; then
        result="电信 163 骨干（AS4134）"
    elif [[ "$asns" =~ (^|[[:space:]])AS(4538|23910)([[:space:]]|$) ]]; then
        result="教育网 CERNET（AS4538/AS23910）"
    fi
    printf '%s' "$result"
}

besttrace_hops() {
    awk '$1 ~ /^[0-9]+$/ && $2 ~ /^[[:xdigit:].:%]+$/ && $2 ~ /[.:]/ {print $2}' "$1"
}

besttrace_print_summary() {
    printf '\nIPv%s 回程汇总（从本机发起）\n' "$family"
    printf '  %s\n' "${summary[@]}"
    printf '\n未到达不等于断网：目标或中间设备可能不回包。线路特征不等于服务商套餐。\n'
}

besttrace_install() {
    local answer tmp rc
    command -v nexttrace >/dev/null 2>&1 && return 0
    echo '将以 root 权限下载并运行 https://nxtrace.org/nt 安装 NextTrace。'
    read -rp '确认安装 NextTrace？[y/N]: ' answer || return 2
    [[ "$answer" =~ ^[Yy]$ ]] || return 2
    (
        exec 200>&-
        tmp=$(mktemp -d) || exit 1
        trap 'rm -rf -- "$tmp"' EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM
        curl --proto '=https' --proto-redir '=https' -fSL --connect-timeout 15 \
            --max-time 120 --retry 2 https://nxtrace.org/nt -o "$tmp/install.sh" || exit 1
        [[ -s "$tmp/install.sh" ]] && bash -n "$tmp/install.sh" || exit 1
        bash "$tmp/install.sh"
    )
    rc=$?
    if (( rc != 0 )) || ! command -v nexttrace >/dev/null 2>&1; then
        echo 'NextTrace 安装未完成，已返回面板。'; return 1
    fi
}

besttrace_check() {
    local family choice target i rc tmp result hops status next native log
    local -a names targets summary=()
    printf '\n回程路由（NextTrace / traceroute）\n'
    printf '  1) IPv4 三网速测\n  2) IPv6 三网速测\n  3) IPv4 多地 + 教育网\n  4) IPv6 三网 + 教育网\n  5) 自定义 IP\n'
    command -v nexttrace >/dev/null 2>&1 || printf '  i) 安装 NextTrace（可选）\n'
    printf '  0) 返回\n'
    read -r -p '请选择（回车测 IPv4 三网）: ' choice || return 0
    case "$choice" in
        1|3|'')
            family=4
            targets=(219.141.147.210 202.106.50.1 221.179.155.161)
            names=(北京电信 北京联通 北京移动)
            if [ "$choice" = 3 ]; then
                targets+=(202.96.209.133 210.22.97.1 211.136.112.200 202.96.128.86 210.21.196.6 120.196.165.24 118.112.11.12 119.6.6.6 211.137.96.205 202.112.14.151)
                names+=(上海电信 上海联通 上海移动 广州电信 广州联通 广州移动 成都电信 成都联通 成都移动 成都教育网)
            fi ;;
        2|4)
            family=6
            targets=(240e:4c:4008::1 2408:8899::8 2409:8088::a)
            names=(电信 联通 移动)
            if [ "$choice" = 4 ]; then targets+=(2001:da8::666); names+=(教育网); fi ;;
        5)
            read -r -p '目标 IPv4 或 IPv6 地址（回车取消）: ' target || return 0
            [ -n "$target" ] || return 0
            if ! target=$(python3 -c 'import ipaddress,sys; print(ipaddress.ip_address(sys.argv[1]))' "$target" 2>/dev/null); then
                printf 'IP 地址无效，或本机没有 Python 3。\n'; pause; return 0
            fi
            family=4; [[ "$target" != *:* ]] || family=6
            names=(自定义); targets=("$target") ;;
        i|I) besttrace_install || :; pause; return 0 ;;
        0) return 0 ;;
        *) menu_invalid; return 0 ;;
    esac
    next=$(command -v nexttrace) || next=''
    native=$(command -v traceroute) || native=''
    if { [ -z "$next" ] && [ -z "$native" ]; } || ! command -v timeout >/dev/null 2>&1; then
        printf '需要 timeout 和至少一个探测工具（NextTrace 或 traceroute）。\n'; pause; return 0
    fi
    # 子进程隔离 trap 和日志；不向探测工具传递面板锁。
    (
        exec 200>&-
        tmp=$(mktemp -d) || exit 1
        trap 'rm -rf -- "$tmp"' EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM
        log="$tmp/trace.log"
        for i in "${!targets[@]}"; do
            target=${targets[i]}
            if [ "$family" = 6 ] && command -v ip >/dev/null 2>&1 && ! ip -6 route get "$target" >/dev/null 2>&1; then
                summary+=("${names[i]} $target：跳过（本机无可用 IPv6 路由）")
                continue
            fi
            printf '\n  [%s/%s] %s %s\n' "$((i + 1))" "${#targets[@]}" "${names[i]}" "$target"
            hops=''; rc=0
            if [ -n "$next" ]; then
                printf '  NextTrace：逐跳显示 IP、ASN 和延迟；* 表示无回应或无 ASN。\n'
                timeout -k 2 15 "$next" "-$family" -q 1 -M -n -C -m 24 "$target" 2>&1 | tee "$log" || rc=$?
                case "$rc" in 130|143) exit "$rc" ;; esac
                hops=$(besttrace_hops "$log")
            fi
            if [ -z "$hops" ] && [ -n "$native" ]; then
                if [ -n "$next" ]; then printf '  NextTrace 未取得跳点，改用本机 traceroute。\n'; fi
                printf '  traceroute（不提供 ASN）：逐跳显示 IP 和延迟。\n'
                rc=0
                timeout -k 2 10 "$native" "-$family" -n -I -q 1 -w 1 -m 24 "$target" 2>&1 | tee "$log" || rc=$?
                case "$rc" in 130|143) exit "$rc" ;; esac
                hops=$(besttrace_hops "$log")
            fi
            case "$rc:$hops" in
                124:*|137:*) status='探测超时' ;;
                0:) status='无响应跳点' ;;
                0:*) if grep -Fxiq -- "$target" <<< "$hops"; then status='已到达'; else status='目标未响应'; fi ;;
                *) status="探测失败（退出码 $rc）" ;;
            esac
            result=''
            if [ -n "$hops" ]; then
                result=" · 末跳 ${hops##*$'\n'} · $(besttrace_analyze_route "$(cat "$log")")"
            fi
            summary+=("${names[i]} $target：$status$result")
        done
        besttrace_print_summary
        pause
    )
}

# ---------- DNS 设置 ----------
DNS_BACKUP="$META_DIR/resolv.conf.bak"

show_dns() {
    local ns
    ns=$(awk '/^nameserver[[:space:]]+/{out = (out ? out ", " : "") $2} END{print out}' /etc/resolv.conf 2>/dev/null)
    if [ -n "$ns" ]; then
        printf '  %b当前 DNS%b  %b%s%b\n' "$DIM" "$PLAIN" "$BLUE" "$ns" "$PLAIN"
    else
        printf '  %b当前 DNS%b  %b未配置 nameserver%b\n' "$DIM" "$PLAIN" "$YELLOW" "$PLAIN"
    fi
    if [ "$INIT_SYS" = "systemd" ] && systemctl is-active --quiet systemd-resolved 2>/dev/null; then
        printf '  %b提示：systemd-resolved 正在运行，直改 resolv.conf 可能被覆盖。%b\n' "$YELLOW" "$PLAIN"
    fi
}

set_dns() {
    local servers="$1" label="$2" s tmp
    local -a list=()
    read -r -a list <<< "$servers"
    if [ "${#list[@]}" -eq 0 ]; then
        echo -e "${RED}未提供有效 DNS 地址。${PLAIN}" >&2
        return 1
    fi
    for s in "${list[@]}"; do
        if ! is_valid_ip "$s"; then
            echo -e "${RED}无效的 DNS IP 地址：${s}（原配置未改动）${PLAIN}" >&2
            return 1
        fi
    done
    mkdir -p "$META_DIR" || return 1
    # 仅在首次切换前备份原始 resolv.conf，避免多次切换冲掉初始备份
    if [ ! -f "$DNS_BACKUP" ] && [ -f /etc/resolv.conf ]; then
        cp /etc/resolv.conf "$DNS_BACKUP" 2>/dev/null
    fi
    tmp=$(mktemp) || return 1
    {
        echo "# generated by sb $(date '+%F %T')"
        for s in "${list[@]}"; do printf 'nameserver %s\n' "$s"; done
    } > "$tmp"
    if ! cat "$tmp" > /etc/resolv.conf; then
        rm -f -- "$tmp"
        echo -e "${RED}写入 /etc/resolv.conf 失败。${PLAIN}" >&2
        return 1
    fi
    rm -f -- "$tmp"
    echo -e "${GREEN}已切换 DNS 为：$label${PLAIN}"
    show_dns
}

menu_dns() {
    local c custom
    while true; do
        menu_header "DNS 设置" "/etc/resolv.conf 解析配置"
        show_dns
        menu_section "常用 DNS"
        menu_option 1 "Cloudflare（1.1.1.1 / 1.0.0.1）"
        menu_option 2 "Google（8.8.8.8 / 8.8.4.4）"
        menu_option 3 "Quad9（9.9.9.9 / 149.112.112.112）"
        menu_option 4 "AliDNS（223.5.5.5 / 223.6.6.6）"
        menu_section "高级"
        menu_option 5 "自定义 DNS（空格分隔多个）"
        menu_option 6 "恢复原始 resolv.conf 备份"
        menu_back
        read_menu_choice "请选择 [0-6]" || return 0
        c="$REPLY"
        case "$c" in
            "") continue ;;
            1) set_dns "1.1.1.1 1.0.0.1 2606:4700:4700::1111" "Cloudflare"; pause ;;
            2) set_dns "8.8.8.8 8.8.4.4 2001:4860:4860::8888" "Google"; pause ;;
            3) set_dns "9.9.9.9 149.112.112.112" "Quad9"; pause ;;
            4) set_dns "223.5.5.5 223.6.6.6" "AliDNS"; pause ;;
            5) read -rp "  输入 DNS（空格分隔，回车取消）: " custom || continue
               if [[ -n "$custom" ]]; then
                   set_dns "$custom" "自定义"
                   pause
               fi ;;
            6) if [ -f "$DNS_BACKUP" ]; then
                   cp "$DNS_BACKUP" /etc/resolv.conf
                   echo -e "  ${GREEN}已恢复备份。${PLAIN}"
                   show_dns
               else
                   echo -e "  ${YELLOW}无备份。${PLAIN}"
               fi
               pause ;;
            0) return ;;
            *) menu_invalid ;;
        esac
    done
}

# ---------- 防火墙 (ufw) 设置 ----------
detect_ssh_ports() {
    local ports=() p conn_port sshd_bin="" cfg_found=0
    if [ -n "${SSH_CONNECTION:-}" ]; then
        conn_port=$(awk '{print $4}' <<< "$SSH_CONNECTION")
        if [[ "$conn_port" =~ ^[0-9]{1,5}$ ]] && validate_port "$((10#$conn_port))"; then
            ports+=("$((10#$conn_port))")
        fi
    fi
    sshd_bin=$(command -v sshd 2>/dev/null || { [ -x /usr/sbin/sshd ] && echo /usr/sbin/sshd; })
    if [ -n "$sshd_bin" ]; then
        while read -r p; do
            if [[ "$p" =~ ^[0-9]{1,5}$ ]] && validate_port "$((10#$p))"; then
                ports+=("$((10#$p))")
                cfg_found=1
            fi
        done < <("$sshd_bin" -T 2>/dev/null | awk '$1 == "port" && $2 ~ /^[0-9]+$/ {print $2}')
    fi
    if [ "$cfg_found" -eq 0 ]; then
        local cfg_files=() f
        for f in /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf; do
            [ -r "$f" ] && cfg_files+=("$f")
        done
        if [ "${#cfg_files[@]}" -gt 0 ]; then
            while read -r p; do
                if [[ "$p" =~ ^[0-9]{1,5}$ ]] && validate_port "$((10#$p))"; then
                    ports+=("$((10#$p))")
                fi
            done < <(awk 'tolower($1) == "port" && $2 ~ /^[0-9]+$/ {print $2}' "${cfg_files[@]}" 2>/dev/null)
        fi
    fi
    if [ "${#ports[@]}" -eq 0 ]; then
        ports=(22)
    fi
    printf '%s\n' "${ports[@]}" | sort -un | awk '{out = (out ? out " " : "") $0} END {print out}'
}

is_ssh_port() {
    local target="$1" ssh_ports
    ssh_ports=$(detect_ssh_ports)
    case " $ssh_ports " in
        *" $target "*) return 0 ;;
        *) return 1 ;;
    esac
}

ufw_port_rule() {
    local action="$1" label="$2" input port proto yn
    local protocols=(tcp udp) args=(allow)
    read -r -p "  ${label}端口（如 443 或 443/tcp，回车取消）: " input || return 0
    [ -n "$input" ] || return 0
    if [[ ! "$input" =~ ^([0-9]{1,5})(/(tcp|udp))?$ ]]; then
        printf '  请输入有效端口，可加 /tcp 或 /udp。\n'
        pause
        return 0
    fi
    port=$((10#${BASH_REMATCH[1]}))
    if [ -n "${BASH_REMATCH[3]}" ]; then protocols=("${BASH_REMATCH[3]}"); fi
    if ! validate_port "$port"; then
        printf '  端口须在 1–65535 之间。\n'
        pause
        return 0
    fi
    if [ "$action" = delete ]; then
        args=(delete allow)
        if [ "${protocols[0]}" = tcp ] && is_ssh_port "$port"; then
            read -r -p "  删除 $port/tcp 放行规则可能影响 SSH 登录，继续？[y/N]: " yn || return 0
            [[ "$yn" =~ ^[Yy]$ ]] || return 0
        fi
    fi
    for proto in "${protocols[@]}"; do
        if ufw "${args[@]}" "$port/$proto"; then
            printf '  %s %s/%s：完成。\n' "$label" "$port" "$proto"
        else
            printf '  %s %s/%s：失败，请查看上方提示。\n' "$label" "$port" "$proto"
        fi
    done
    pause
}

menu_firewall() {
    local detected_ssh ufw_out ufw_stat sp yn allow_ok
    if ! command -v ufw &>/dev/null; then
        menu_header "防火墙管理" "未安装 UFW，不会自动安装或启用防火墙。"
        case "$OS_FAMILY" in
            debian) printf '  如需使用本菜单，可手动安装：apt install ufw\n' ;;
            alpine) printf '  如需使用本菜单，可手动安装：apk add ufw iptables ip6tables\n' ;;
            *) printf '  本菜单仅管理 UFW；若使用 firewalld 或 nftables，请用对应工具。\n' ;;
        esac
        pause
        return 0
    fi
    while true; do
        detected_ssh=$(detect_ssh_ports)
        ufw_out=$(LC_ALL=C ufw status 2>/dev/null) || ufw_out=''
        case "$ufw_out" in
            'Status: active'*)   ufw_stat="${GREEN}已启用${PLAIN}" ;;
            'Status: inactive'*) ufw_stat="${YELLOW}未启用${PLAIN}" ;;
            *)                  ufw_stat="${YELLOW}状态读取失败${PLAIN}" ;;
        esac
        menu_header "防火墙管理 (UFW)" "" "$ufw_stat · SSH ${detected_ssh}/TCP"
        menu_section "端口规则"
        menu_option 1 "放行端口（裸端口 = TCP + UDP）"
        menu_option 2 "删除放行规则"
        menu_option 3 "查看已配置规则"
        menu_section "防火墙开关"
        menu_option 4 "启用（先放行 SSH）"
        menu_option 5 "停用"
        menu_option 6 "重载"
        menu_back
        read_menu_choice "请选择 [0-6]" || return 0
        case "$REPLY" in
            "") continue ;;
            1) ufw_port_rule allow 放行 ;;
            2) ufw_port_rule delete 删除 ;;
            3) ufw show added; pause ;;
            4) read -r -p "  先放行 SSH（TCP: $detected_ssh）再启用 UFW？[y/N]: " yn || return 0
               [[ "$yn" =~ ^[Yy]$ ]] || continue
               allow_ok=1
               for sp in $detected_ssh; do
                   if ! ufw allow "${sp}/tcp"; then
                       printf '  SSH 端口 %s/tcp 放行失败，未启用 UFW。\n' "$sp"
                       allow_ok=0
                       break
                   fi
               done
               if [ "$allow_ok" -eq 1 ]; then ufw --force enable; fi
               pause ;;
            5) read -r -p '  确定停用 UFW？[y/N]: ' yn || return 0
               [[ "$yn" =~ ^[Yy]$ ]] || continue
               ufw disable; pause ;;
            6) ufw reload; pause ;;
            0) return 0 ;;
            *) menu_invalid ;;
        esac
    done
}

# ==================== 网络加速（BBR / BBRv3 拥塞控制） ====================
# 关键点："bbr" 只是内核里的一个算法名，跑的是 v1 还是 v3 由内核决定
#（自编译 bbr3 内核 / 打了 BBRv3 补丁的发行版内核）。
# 判定依据只有两条硬证据：内核 release 名 + tcp_bbr 模块的 version 字段（bbr3 内核 = 3）。
# 队列统一用 fq_codel：XDflight/bbr3-debs 的内核是 defconfig 构建（CONFIG_NET_SCH_FQ 未开），
# 所以「BBR + fq」只在内核实测支持时才切；要 fq 得换带 SCH_FQ 的内核源（XanMod 等）。
BBR_CONF="/etc/sysctl.d/99-zz-bbr-mode.conf"   # 字母序排在 99-vpsbox-bbr.conf 之后，最后生效
BBR3_REPO="XDflight/bbr3-debs"                 # BBRv3 内核 deb 源（与本机 6.1.187-bbr3 同源）

bbr_kernel_label() {
    local k mt maj min
    k=$(uname -r)
    case "$k" in
        *bbr3*|*bbrv3*|*xanmod*) echo "v3"; return ;;
        *bbrplus*)               echo "plus"; return ;;
    esac
    mt=$(command -v modinfo >/dev/null 2>&1 && modinfo -F version tcp_bbr 2>/dev/null)
    [ "$mt" = "3" ] && { echo "v3"; return; }
    # 主线内核自带新版 BBR 代码但不打版本戳（6.12 的 tcp_bbr.c 里就有 bbr_beta / bbr_ecn_alpha_gain
    # 这类 v3 才有的符号），所以 ≥6.12 的主线内核只能报“疑似”，不算硬判定。
    maj=${k%%.*}; min=$(printf '%s' "$k" | cut -d. -f2)
    if [ -n "$maj" ] && [ -n "$min" ] && { [ "$maj" -gt 6 ] || { [ "$maj" -eq 6 ] && [ "$min" -ge 12 ]; }; } 2>/dev/null; then
        echo "v3u"; return
    fi
    echo "v1"
}

bbr_kernel_desc() {
    case "$(bbr_kernel_label)" in
        v3)   echo -e "${YELLOW}BBRv3${PLAIN}" ;;
        v3u)  echo -e "${YELLOW}疑似 BBRv3${PLAIN}${GREEN}（≥6.12 主线自带新版 BBR，未打版本戳）${PLAIN}" ;;
        plus) echo -e "${YELLOW}BBRplus${PLAIN}" ;;
        *)    echo -e "${GREEN}非 BBRv3（内核原生 bbr v1/v2）${PLAIN}" ;;
    esac
}

# 内核有没有 fq 队列算法：先看模块树 / 内核 config，都判不出再在 lo 上试挂一次
bbr_fq_available() {
    local cfg
    command -v modinfo >/dev/null 2>&1 && modinfo -k "$(uname -r)" sch_fq >/dev/null 2>&1 && return 0
    cfg="/boot/config-$(uname -r)"                 # Debian/Ubuntu 有；Alpine 无此文件，直接跳到 tc 实测
    if [ -r "$cfg" ]; then
        grep -qE '^CONFIG_NET_SCH_FQ=[ym]' "$cfg" && return 0
        return 1
    fi
    command -v tc >/dev/null 2>&1 || bbr_require_tc
    tc qdisc add dev lo root fq >/dev/null 2>&1 && { tc qdisc del dev lo root >/dev/null 2>&1; return 0; }
    return 1
}

bbr_default_iface() { ip -o -4 route show default 2>/dev/null | awk '{print $5; exit}'; }

bbr_os_family() {
    case "$OS_FAMILY" in
        debian) echo "debian" ;;
        redhat) echo "rhel" ;;
        *)      echo "${OS_FAMILY:-unknown}" ;;
    esac
}

# 队列操作要 tc（iproute2）；Alpine 基础系统不自带，按需装一次
bbr_require_tc() {
    command -v tc >/dev/null 2>&1 && return 0
    if [ "$OS_FAMILY" = "alpine" ]; then
        echo -e "${BLUE}正在安装 iproute2（提供 tc）...${PLAIN}"
        apk add --no-cache iproute2 >/dev/null 2>&1
    fi
    command -v tc >/dev/null 2>&1
}

bbr_status_short() {
    local iface
    iface=$(bbr_default_iface)
    echo -e "  内核      : ${YELLOW}$(uname -r)${PLAIN}    BBR 版本: $(bbr_kernel_desc)"
    echo -e "  拥塞算法  : ${YELLOW}$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)${PLAIN}    默认队列: ${YELLOW}$(sysctl -n net.core.default_qdisc 2>/dev/null)${PLAIN}"
    echo -e "  可用算法  : $(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null)"
    if [ -n "$iface" ] && command -v tc >/dev/null 2>&1; then
        echo -e "  ${iface} 实际队列: $(tc qdisc show dev "$iface" 2>/dev/null | head -1)"
    fi
}

bbr_show_status() {
    echo -e "\n  ${CYAN}▌ 拥塞控制状态${PLAIN}"
    bbr_status_short
    echo -e "\n  判定依据 : 内核 $(uname -r) / tcp_bbr 模块 version=$(command -v modinfo >/dev/null 2>&1 && modinfo -F version tcp_bbr 2>/dev/null || echo 未知)"
    echo -e "  持久化   : ${BBR_CONF}"
    if [ -f "$BBR_CONF" ]; then sed 's/^/    /' "$BBR_CONF"; else echo -e "    ${YELLOW}(本面板尚未写入该文件)${PLAIN}"; fi
    echo -e "\n  ${YELLOW}说明：换内核后算法名仍是 bbr，v1/v3 由内核决定，不需要改这里的配置。${PLAIN}"
}

# 写入持久化 + 立即生效 + 回读校验；$1=算法 $2=队列 $3=显示名
# 先拿 tc 实测内核支不支持该队列：不支持就直接拒绝、一点都不改（否则把内核没编译的 qdisc
# 写进 sysctl.d，开机会静默失败），回读不一致时还要把配置文件恢复原样。
bbr_apply() {
    local cc="$1" qdisc="$2" label="$3" avail iface cur_cc cur_qd cur_qd_live bak="" have_tc=0
    bbr_require_tc && have_tc=1
    if [ "$cc" = "bbr" ]; then
        modprobe tcp_bbr >/dev/null 2>&1 || true
    fi
    avail=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null)
    if ! printf '%s\n' $avail | grep -x -- "$cc" >/dev/null; then
        echo -e "${RED}当前内核不支持 ${cc}（可用: ${avail}）${PLAIN}"
        return 1
    fi

    iface=$(bbr_default_iface)
    if [ -n "$iface" ] && [ "$have_tc" = "1" ]; then
        cur_qd_live=$(tc qdisc show dev "$iface" 2>/dev/null | awk 'NR==1{print $2}')
        if [ "$cur_qd_live" != "$qdisc" ]; then
            # 默认队列只影响新建的网卡队列，已在跑的网卡必须手动替换；顺便用它验证内核是否支持
            if ! tc qdisc replace dev "$iface" root "$qdisc" >/dev/null 2>&1; then
                echo -e "${RED}当前内核没有 ${qdisc} 这个队列算法（tc 替换失败），配置未做任何改动。${PLAIN}"
                echo -e "${YELLOW}   ${iface} 现用 ${cur_qd_live}；要 ${qdisc} 只能换一个带该算法（CONFIG_NET_SCH_FQ）的内核。${PLAIN}"
                return 1
            fi
        fi
    fi

    [ "$have_tc" = "0" ] && echo -e "${YELLOW}没有 tc（iproute2 未装）-> 跳过队列实测/替换，只写 sysctl 持久化。${PLAIN}"

    mkdir -p /etc/sysctl.d
    [ -f "$BBR_CONF" ] && { bak=$(mktemp); cp -p "$BBR_CONF" "$bak"; }
    {
        echo "# ${label} —— 由 sb 管理面板写入 $(date '+%Y-%m-%d %H:%M')"
        echo "net.core.default_qdisc = ${qdisc}"
        echo "net.ipv4.tcp_congestion_control = ${cc}"
    } > "$BBR_CONF"
    chmod 644 "$BBR_CONF"

    sysctl -q -w "net.core.default_qdisc=${qdisc}" "net.ipv4.tcp_congestion_control=${cc}" >/dev/null 2>&1

    cur_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
    cur_qd=$(sysctl -n net.core.default_qdisc 2>/dev/null)
    if [ "$cur_cc" = "$cc" ] && [ "$cur_qd" = "$qdisc" ]; then
        rm -f "$bak"
        local live="n/a"
        [ "$have_tc" = "1" ] && live=$(tc qdisc show dev "${iface:-eth0}" 2>/dev/null | awk 'NR==1{print $2}')
        echo -e "${GREEN}已切换到 ${label}${PLAIN}"
        echo -e "   算法=${cur_cc}  默认队列=${cur_qd}  ${iface:-?} 实际队列=${live}"
        echo -e "   持久化=${BBR_CONF}（重启后自动生效）"
        echo -e "${YELLOW}   注意：已建立的 TCP 连接沿用旧算法，新连接才生效。${PLAIN}"
    else
        if [ -n "$bak" ]; then cp -p "$bak" "$BBR_CONF"; else rm -f "$BBR_CONF"; fi
        rm -f "$bak"
        echo -e "${RED}回读校验不一致：算法=${cur_cc} 队列=${cur_qd}（期望 ${cc} / ${qdisc}）${PLAIN}"
        echo -e "${YELLOW}   已把 ${BBR_CONF} 恢复原样。${PLAIN}"
        return 1
    fi
}

bbr_set_bbr() {
    bbr_apply bbr fq_codel "BBR + fq_codel" || return 1
    case "$(bbr_kernel_label)" in
        v3)  echo -e "${YELLOW}   本机是 BBRv3 内核 → 实际生效的就是 BBRv3 + fq_codel。${PLAIN}" ;;
        v3u) echo -e "${YELLOW}   本机内核 ≥6.12，自带新版 BBR 代码，大概率就是 BBRv3。${PLAIN}" ;;
        *)   echo -e "${YELLOW}   提示：本机内核不是 BBRv3，想要 v3 请用菜单里的「安装 BBRv3 内核」。${PLAIN}" ;;
    esac
}

# 切「BBR + fq」：先确认内核真有 fq，没有就别切（否则只会报错/无效）
bbr_set_bbr_fq() {
    if ! bbr_fq_available; then
        echo -e "${YELLOW}本机内核 $(uname -r) 没有 fq 队列算法，切 fq 没意义。${PLAIN}"
        echo -e "   ${BBR3_REPO} 的内核是 defconfig 构建（CONFIG_NET_SCH_FQ 未开）；要 fq 得换带 fq 的内核源（XanMod / Fridream）。"
        read -rp "  改切「BBR + fq_codel」？[Y/n]: " y
        case "$y" in n|N) echo -e "${YELLOW}已取消。${PLAIN}"; return ;; esac
        bbr_set_bbr; return
    fi
    bbr_apply bbr fq "BBR + fq" || return 1
    [ "$(bbr_kernel_label)" = "v3" ] && echo -e "${YELLOW}   本机是 BBRv3 内核 → 实际生效的就是 BBRv3 + fq。${PLAIN}"
    return 0
}

# 装完内核先离线核验新内核能力（fq / BBRv3），别等重启完才发现缺东西
bbr_post_install_check() {
    local cfg krel fq ver
    cfg=$(ls -1t /boot/config-* 2>/dev/null | head -1)      # 最新装的内核 = 本次装的那个
    [ -n "$cfg" ] || { echo -e "${YELLOW}  （没找到 /boot/config-*，跳过能力自检）${PLAIN}"; return 0; }
    krel=${cfg#/boot/config-}
    fq=$(grep -E '^CONFIG_NET_SCH_FQ=' "$cfg" | head -1 | cut -d= -f2)
    ver=$(modinfo -k "$krel" -F version tcp_bbr 2>/dev/null)
    echo -e "${BLUE}--- 最新内核能力自检（${krel}）---${PLAIN}"
    if [ "$fq" = "y" ] || [ "$fq" = "m" ]; then
        echo -e "  fq 队列 : ${GREEN}支持${PLAIN}（CONFIG_NET_SCH_FQ=${fq}）"
    else
        echo -e "  fq 队列 : ${YELLOW}不支持${PLAIN}（CONFIG_NET_SCH_FQ 未开）→ 用 fq_codel"
    fi
    if [ "$ver" = "3" ]; then
        echo -e "  BBR     : ${GREEN}BBRv3${PLAIN}（tcp_bbr 模块 version=3）"
    else
        echo -e "  BBR     : ${YELLOW}非 BBRv3${PLAIN}（tcp_bbr version=${ver:-无}）"
    fi
}

bbr_list_kernels() {
    if command -v dpkg-query >/dev/null 2>&1; then
        echo -e "\n  ${CYAN}▌ 已安装内核（dpkg）${PLAIN}"
        dpkg-query -W -f='${db:Status-Abbrev}|${Package}|${Version}\n' 'linux-image*' 2>/dev/null \
            | awk -F'|' '$1 ~ /^ii/ && $2 !~ /-common$/ {printf "  %s  %s\n", $2, $3}'
    elif command -v rpm >/dev/null 2>&1; then
        echo -e "\n  ${CYAN}▌ 已安装内核（rpm）${PLAIN}"
        rpm -qa 2>/dev/null | grep -E '^kernel' | sort -V | sed 's/^/  /'
    else
        echo -e "${RED}未找到 dpkg / rpm，无法列出内核。${PLAIN}"; return
    fi
    echo -e "  当前运行 : ${GREEN}$(uname -r)${PLAIN}"
}

# 从 BBR3_REPO 安装 BBRv3 内核（deb 系；不自动重启）
# 注：这些包是 defconfig 构建，没有 CONFIG_NET_SCH_FQ → 装完用 fq_codel。
bbr_install_kernel() {
    local arch fam resp tags sel tag url_img url_hdr tmp i hdr_file
    arch=$(uname -m)
    [ "$arch" = "x86_64" ] || { echo -e "${RED}${BBR3_REPO} 只提供 amd64 的 deb（当前 ${arch}）。ARM 请用发行版自带内核。${PLAIN}"; return 1; }
    fam=$(bbr_os_family)
    [ "$fam" = "debian" ] || {
        echo -e "${RED}BBRv3 内核安装只处理 deb 系（Debian / Ubuntu），当前系统判定为 ${fam}。${PLAIN}"
        [ "$fam" = "alpine" ] && echo -e "${YELLOW}   Alpine 请用官方内核：apk add linux-lts（或 linux-virt / linux-edge），重启后在菜单里选一次「BBR + fq_codel」。${PLAIN}"
        return 1
    }

    echo -e "${BLUE}正在从 ${BBR3_REPO} 获取可用版本...${PLAIN}"
    resp=$(curl -sL --max-time 25 "https://api.github.com/repos/${BBR3_REPO}/releases?per_page=100" 2>/dev/null)
    tags=$(jq -r '.[].tag_name' <<<"$resp" 2>/dev/null | grep -E -- '-bbr3-amd64$' | head -6)
    if [ -z "$tags" ]; then
        echo -e "${RED}取不到版本列表（GitHub API 限流 / 无外网）。退路：VPSBox 的 BBR 菜单，或手动 dpkg 安装 deb。${PLAIN}"
        return 1
    fi

    echo -e "${BLUE}可用 BBRv3 内核（新 -> 旧）：${PLAIN}"
    i=0
    while read -r tag; do
        [ -z "$tag" ] && continue
        i=$((i+1))
        echo -e "  ${GREEN}${i})${PLAIN} ${tag}"
    done <<< "$tags"
    read -rp "选择编号（回车取消）: " sel
    [ -z "$sel" ] && { echo -e "${YELLOW}已取消。${PLAIN}"; return; }
    case "$sel" in *[!0-9]*) echo -e "${RED}无效编号。${PLAIN}"; return 1 ;; esac
    tag=$(printf '%s\n' "$tags" | sed -n "${sel}p")
    [ -n "$tag" ] || { echo -e "${RED}无效编号。${PLAIN}"; return 1; }

    url_img=$(jq -r --arg t "$tag" '.[] | select(.tag_name==$t) | .assets[].browser_download_url' <<<"$resp" 2>/dev/null | grep -E '/linux-image-[^/]*amd64\.deb$' | head -1)
    url_hdr=$(jq -r --arg t "$tag" '.[] | select(.tag_name==$t) | .assets[].browser_download_url' <<<"$resp" 2>/dev/null | grep -E '/linux-headers-[^/]*amd64\.deb$' | head -1)
    [ -n "$url_img" ] || { echo -e "${RED}该版本没有 amd64 image 资产。${PLAIN}"; return 1; }

    tmp=$(mktemp -d /tmp/bbr3-XXXXXX) || return 1
    echo -e "${BLUE}正在下载 $(basename "$url_img") ...${PLAIN}"
    if ! curl -fL --max-time 600 -o "$tmp/$(basename "$url_img")" "$url_img"; then
        rm -rf -- "$tmp"
        echo -e "${RED}image 下载失败，已清理临时目录。${PLAIN}"
        return 1
    fi
    if [ -n "$url_hdr" ]; then
        hdr_file="$tmp/$(basename "$url_hdr")"
        echo -e "${BLUE}正在下载 $(basename "$url_hdr") ...${PLAIN}"
        if ! curl -fL --max-time 600 -o "$hdr_file" "$url_hdr"; then
            rm -f -- "$hdr_file"
            echo -e "${YELLOW}  headers 下载失败（已移除残余文件），只装 image。${PLAIN}"
        fi
    fi

    echo -e "\n${YELLOW}即将 dpkg 安装 ${tag} 并更新 GRUB 默认项。${PLAIN}"
    echo -e "${RED}注意：需要重启才生效；新内核起不来时用 VPS 控制台（VNC）选旧内核回退。${PLAIN}"
    echo -e "${YELLOW}  注：${BBR3_REPO} 的内核是 defconfig 构建 -> 没有 fq（只有 fq_codel）。${PLAIN}"
    read -rp "确认安装？输入 yes 继续: " conf
    [ "$conf" = "yes" ] || { rm -rf -- "$tmp"; echo -e "${YELLOW}已取消并清理临时文件。${PLAIN}"; return; }

    if dpkg -i "$tmp"/*.deb; then
        rm -rf -- "$tmp"
        command -v update-grub >/dev/null 2>&1 && update-grub 2>/dev/null || grub-mkconfig -o /boot/grub/grub.cfg 2>/dev/null
        echo -e "${GREEN}安装完成，重启后生效： ${YELLOW}reboot${PLAIN}"
        bbr_post_install_check
        echo -e "   重启回来后在「网络加速」里选一次「BBR + fq_codel」确认即可。"
    else
        echo -e "${RED}dpkg 安装失败，尝试补齐依赖...${PLAIN}"
        if apt-get -f install -y && update-grub 2>/dev/null; then
            rm -rf -- "$tmp"
            echo -e "${GREEN}依赖已补齐并完成安装。${PLAIN}"
        else
            echo -e "${YELLOW}若仍失败，deb 文件保留在 ${tmp} 可手动处理。${PLAIN}"
            return 1
        fi
    fi
}

# ==================== TCP 缓冲区调优 ====================
# 只调「上限」(rmem_max/wmem_max 与 tcp_rmem/tcp_wmem 的 max)，min/default 保持内核自动调优默认，
# 也不动 fq_codel 队列。推荐值按 BDP(带宽×RTT) 估算并用物理内存兜底，避开 OU-SB 那种
# 把 default 一起改小、反复 `>>` 追加、无基线无回滚的坑。
TCP_BUF_CONF="/etc/sysctl.d/99-zz-tcp-buf.conf"
TCP_BUF_BASELINE="/etc/sysctl.d/.tcp-buf-baseline"   # 隐藏文件（非 .conf，sysctl 不加载）：首次改前的内核原值

tcp_mem_total_mb() { awk '/^MemTotal:/ {print int($2/1024); exit}' /proc/meminfo 2>/dev/null || echo 1024; }
tcp_bytes_to_mb()  { awk -v b="${1:-0}" 'BEGIN{printf "%.1f", b/1048576}'; }

# 推荐上限(MB)：参考链路 BDP + 物理内存兜底
tcp_buf_recommend_mb() {
    local ram rec cap
    ram=$(tcp_mem_total_mb)
    # 参考 BDP：~200Mbps × 150ms ÷ 8 ≈ 3.75MB，取 2× 余量 ≈ 8MB；大内存放宽到 16MB
    if [ "$ram" -ge 4096 ]; then rec=16; else rec=8; fi
    # 物理内存兜底：单条上限不超过内存的 1/32（即便开很多连接也安全）
    cap=$(( ram / 32 )); [ "$cap" -lt 4 ] && cap=4
    [ "$rec" -gt "$cap" ] && rec=$cap
    echo "$rec"
}

tcp_buf_status() {
    local rm wm tr tw ovr
    rm=$(sysctl -n net.core.rmem_max 2>/dev/null)
    wm=$(sysctl -n net.core.wmem_max 2>/dev/null)
    tr=$(sysctl -n net.ipv4.tcp_rmem 2>/dev/null)
    tw=$(sysctl -n net.ipv4.tcp_wmem 2>/dev/null)
    if [ -f "$TCP_BUF_CONF" ]; then ovr="${GREEN}已写入 ${TCP_BUF_CONF}${PLAIN}"; else ovr="${YELLOW}无（用内核默认）${PLAIN}"; fi
    echo -e "  rmem_max / wmem_max  : ${YELLOW}$(tcp_bytes_to_mb "$rm") MB / $(tcp_bytes_to_mb "$wm") MB${PLAIN}"
    echo -e "  tcp_rmem(min/def/max): ${YELLOW}${tr}${PLAIN}"
    echo -e "  tcp_wmem(min/def/max): ${YELLOW}${tw}${PLAIN}"
    echo -e "  物理内存 : ${YELLOW}$(tcp_mem_total_mb) MB${PLAIN}    面板覆盖 : ${ovr}"
}

# 首次改前把当前 4 个值存成基线，供「恢复」用（已存在就不覆盖）
tcp_buf_save_baseline() {
    [ -f "$TCP_BUF_BASELINE" ] && return 0
    {
        echo "# sb 面板 TCP 缓冲区基线（首次调优前的内核原值）$(date '+%Y-%m-%d %H:%M')"
        echo "rmem_max=$(sysctl -n net.core.rmem_max 2>/dev/null)"
        echo "wmem_max=$(sysctl -n net.core.wmem_max 2>/dev/null)"
        echo "tcp_rmem=$(sysctl -n net.ipv4.tcp_rmem 2>/dev/null)"
        echo "tcp_wmem=$(sysctl -n net.ipv4.tcp_wmem 2>/dev/null)"
    } > "$TCP_BUF_BASELINE"
    chmod 600 "$TCP_BUF_BASELINE"
}

# $1 = 目标上限 MB；只抬 max，保留 min/default = 当前内核自动调优值
tcp_buf_apply() {
    local mb="$1" ram max cur_rm cur_wm def_r def_w bak=""
    case "$mb" in ''|*[!0-9]*) echo -e "${RED}请输入纯数字 MB。${PLAIN}"; return 1 ;; esac
    if [ "$mb" -lt 1 ] || [ "$mb" -gt 512 ]; then
        echo -e "${RED}请输入 1-512 之间的 MB。${PLAIN}"; return 1
    fi
    ram=$(tcp_mem_total_mb); max=$(( mb * 1024 * 1024 ))
    # 内存护栏：单条上限 > 内存 1/8 时要人确认（连接多可能吃光内存）
    if [ "$max" -gt $(( ram * 1024 * 1024 / 8 )) ]; then
        echo -e "${YELLOW}${mb}MB 超过物理内存(${ram}MB)的 1/8，连接多时有 OOM 风险。${PLAIN}"
        read -rp "  仍要继续？[y/N]: " y; case "$y" in y|Y) ;; *) echo -e "${YELLOW}已取消。${PLAIN}"; return 1 ;; esac
    fi
    def_r=$(sysctl -n net.ipv4.tcp_rmem 2>/dev/null | awk '{print $1, $2}'); [ -n "$def_r" ] || def_r="4096 131072"
    def_w=$(sysctl -n net.ipv4.tcp_wmem 2>/dev/null | awk '{print $1, $2}'); [ -n "$def_w" ] || def_w="4096 16384"

    tcp_buf_save_baseline
    mkdir -p /etc/sysctl.d
    [ -f "$TCP_BUF_CONF" ] && { bak=$(mktemp); cp -p "$TCP_BUF_CONF" "$bak"; }
    {
        echo "# TCP 缓冲区上限 ${mb}MB —— 由 sb 管理面板写入 $(date '+%Y-%m-%d %H:%M')"
        echo "net.core.rmem_max = ${max}"
        echo "net.core.wmem_max = ${max}"
        echo "net.ipv4.tcp_rmem = ${def_r} ${max}"
        echo "net.ipv4.tcp_wmem = ${def_w} ${max}"
    } > "$TCP_BUF_CONF"
    chmod 644 "$TCP_BUF_CONF"

    sysctl -q -w "net.core.rmem_max=${max}" "net.core.wmem_max=${max}" \
        "net.ipv4.tcp_rmem=${def_r} ${max}" "net.ipv4.tcp_wmem=${def_w} ${max}" >/dev/null 2>&1

    cur_rm=$(sysctl -n net.core.rmem_max 2>/dev/null)
    cur_wm=$(sysctl -n net.core.wmem_max 2>/dev/null)
    if [ "$cur_rm" = "$max" ] && [ "$cur_wm" = "$max" ]; then
        rm -f "$bak"
        echo -e "${GREEN}TCP 缓冲区上限已设为 ${mb} MB（min/default 保持内核默认，队列不变）${PLAIN}"
        echo -e "   持久化=${TCP_BUF_CONF}（重启后自动生效）"
        echo -e "${YELLOW}   注意：只影响新建连接；代理转发瓶颈通常在 CPU/队列，缓冲区够用即可。${PLAIN}"
    else
        if [ -n "$bak" ]; then cp -p "$bak" "$TCP_BUF_CONF"; else rm -f "$TCP_BUF_CONF"; fi
        rm -f "$bak"
        echo -e "${RED}回读不一致：rmem_max=${cur_rm} wmem_max=${cur_wm}（期望 ${max}）-> 已回滚配置。${PLAIN}"
        return 1
    fi
}

# 带宽(Mbps) × RTT(ms) 估算 BDP -> 推荐 MB
tcp_buf_estimate() {
    local bw rtt bdp mb
    read -rp "  估算带宽 (Mbps, 回车默认 200): " bw; bw=${bw:-200}
    read -rp "  往返延迟 RTT (ms, 回车默认 150): " rtt; rtt=${rtt:-150}
    case "${bw}${rtt}" in *[!0-9]*) echo -e "${RED}带宽/RTT 需为纯数字。${PLAIN}"; return 1 ;; esac
    { [ "$bw" -gt 0 ] && [ "$rtt" -gt 0 ]; } || { echo -e "${RED}带宽/RTT 需大于 0。${PLAIN}"; return 1; }
    # BDP(字节) = 带宽(bit/s) × RTT(s) ÷ 8；取 2× 余量后向上取整到整数 MB
    bdp=$(( bw * 1000000 / 8 * rtt / 1000 ))
    mb=$(( (bdp * 2 + 1048575) / 1048576 )); [ "$mb" -lt 1 ] && mb=1
    echo -e "  BDP ≈ $(tcp_bytes_to_mb "$bdp") MB -> 含 2× 余量推荐 ${GREEN}${mb} MB${PLAIN}"
    read -rp "  按此值应用？[Y/n]: " y; case "$y" in n|N) echo -e "${YELLOW}已取消。${PLAIN}"; return ;; esac
    tcp_buf_apply "$mb"
}

tcp_buf_restore() {
    local b_rm b_wm b_tr b_tw
    if [ -f "$TCP_BUF_BASELINE" ]; then
        b_rm=$(grep '^rmem_max=' "$TCP_BUF_BASELINE" | cut -d= -f2-)
        b_wm=$(grep '^wmem_max=' "$TCP_BUF_BASELINE" | cut -d= -f2-)
        b_tr=$(grep '^tcp_rmem=' "$TCP_BUF_BASELINE" | cut -d= -f2-)
        b_tw=$(grep '^tcp_wmem=' "$TCP_BUF_BASELINE" | cut -d= -f2-)
        rm -f "$TCP_BUF_CONF"
        [ -n "$b_rm" ] && sysctl -q -w "net.core.rmem_max=${b_rm}" >/dev/null 2>&1
        [ -n "$b_wm" ] && sysctl -q -w "net.core.wmem_max=${b_wm}" >/dev/null 2>&1
        [ -n "$b_tr" ] && sysctl -q -w "net.ipv4.tcp_rmem=${b_tr}" >/dev/null 2>&1
        [ -n "$b_tw" ] && sysctl -q -w "net.ipv4.tcp_wmem=${b_tw}" >/dev/null 2>&1
        rm -f "$TCP_BUF_BASELINE"
        echo -e "${GREEN}已恢复到首次调优前的内核原值，并删除面板覆盖。${PLAIN}"
    elif [ -f "$TCP_BUF_CONF" ]; then
        rm -f "$TCP_BUF_CONF"
        echo -e "${YELLOW}已删除面板覆盖 ${TCP_BUF_CONF}（无基线记录）。${PLAIN}"
        echo -e "${YELLOW}运行时值将在重启后由内核重新自动计算；或手动 sysctl 调整。${PLAIN}"
    else
        echo -e "${YELLOW}本面板未写入任何 TCP 缓冲区覆盖，无需恢复。${PLAIN}"
    fi
}

menu_tcp_buf() {
    local rec c mb
    while true; do
        menu_header "TCP 缓冲区调优" "只抬 socket 缓冲上限，不动 fq_codel 队列"
        tcp_buf_status
        rec=$(tcp_buf_recommend_mb)
        echo -e "\n  ${DIM}参考：BDP = 带宽 × RTT ÷ 8，200Mbps/150ms 约 8MB；跨区大带宽可到 16MB。${PLAIN}"
        menu_section "设置上限"
        menu_option 1 "推荐值（${rec} MB，按内存兜底）"
        menu_option 2 "8 MB（均衡）"
        menu_option 3 "16 MB（高带宽 / 高延迟）"
        menu_option 4 "32 MB（大内存 + 长肥管道）"
        menu_option 5 "自定义 MB"
        menu_option 6 "按 带宽×RTT 估算"
        menu_section "恢复"
        menu_option 7 "恢复内核默认（删除本面板覆盖）"
        menu_back
        read_menu_choice "请选择 [0-7]" || return 0
        c="$REPLY"
        case "$c" in
            "") continue ;;
            1) tcp_buf_apply "$rec"; pause ;;
            2) tcp_buf_apply 8; pause ;;
            3) tcp_buf_apply 16; pause ;;
            4) tcp_buf_apply 32; pause ;;
            5) read -rp "  输入缓冲区上限 (MB, 1-512, 回车取消): " mb || continue
               [[ -n "$mb" ]] && { tcp_buf_apply "$mb"; pause; } ;;
            6) tcp_buf_estimate; pause ;;
            7) tcp_buf_restore; pause ;;
            0) return ;;
            *) menu_invalid ;;
        esac
    done
}

menu_bbr_advanced() {
    while true; do
        menu_header "网络加速 · 高级选项"
        menu_option 1 "查看完整状态"
        menu_option 2 "切换 BBR + fq（需内核支持）"
        menu_option 3 "查看已安装内核"
        menu_option 4 "安装 BBRv3 内核（仅 Debian 系）"
        menu_back
        read_menu_choice "请选择 [0-4]" || return 0
        case "$REPLY" in
            "") continue ;;
            1) bbr_show_status; pause ;;
            2) bbr_set_bbr_fq; pause ;;
            3) bbr_list_kernels; pause ;;
            4) bbr_install_kernel; pause ;;
            0) return 0 ;;
            *) menu_invalid ;;
        esac
    done
}

menu_bbr() {
    local cc_now qd_now
    while true; do
        cc_now=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null) || cc_now=''
        qd_now=$(sysctl -n net.core.default_qdisc 2>/dev/null) || qd_now=''
        menu_header "网络加速" "" "${cc_now:-未知} + ${qd_now:-未知} · $(bbr_kernel_desc)"
        menu_option 1 "启用 BBR（推荐队列 fq_codel）"
        menu_option 2 "切回 CUBIC + fq_codel"
        menu_option 3 "TCP 缓冲区"
        menu_option 4 "高级选项（状态 / 队列 / 内核）"
        menu_back
        read_menu_choice "请选择 [0-4]" || return 0
        case "$REPLY" in
            "") continue ;;
            1) bbr_set_bbr; pause ;;
            2) bbr_apply cubic fq_codel "CUBIC + fq_codel"; pause ;;
            3) menu_tcp_buf ;;
            4) menu_bbr_advanced ;;
            0) return 0 ;;
            *) menu_invalid ;;
        esac
    done
}

# ==================== SSH Bark 告警（systemd / journald） ====================
ssh_bark_worker() {
    python3 -c "$(cat <<'PY'
import base64, datetime, ipaddress, json, os, re, socket, subprocess, sys, tempfile
from collections import OrderedDict
from urllib import request
from urllib.parse import unquote, urlsplit

success = re.compile(r"^Accepted \S+ for (\S+) from (\S+) port \d+\b")
failure = re.compile(r"^Failed \S+ for (?:invalid user )?(\S+) from (\S+) port \d+\b")

class NoRedirect(request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None

opener = request.build_opener(request.ProxyHandler({}), NoRedirect())

def config(server, key):
    if not re.fullmatch(r"https://[^\s\\]+", server):
        raise ValueError()
    url = urlsplit(server)
    if not url.hostname or url.username is not None or url.port == 0 or any(c in server for c in '?#'):
        raise ValueError()
    if not re.fullmatch(r"[-A-Za-z0-9_]{8,128}", key):
        raise ValueError()
    return {"endpoint": server.rstrip('/') + '/push', "key": key}

def webhook_config(value):
    if not re.fullmatch(r"https://[^\s\\]+", value) or any(c in value for c in '?#'):
        raise ValueError()
    url = urlsplit(value)
    if url.netloc.count('@') > 1:
        raise ValueError()
    prefix, _, key = url.path.rstrip('/').rpartition('/')
    host = url.netloc.rsplit('@', 1)[-1]
    cfg = config(f'https://{host}{prefix}', key)
    if url.username is not None:
        user = unquote(url.username, errors='strict')
        password = unquote(url.password or '', errors='strict')
        if not user or not password or ':' in user or any(ord(c) < 32 or ord(c) == 127 for c in user + password):
            raise ValueError()
        cfg['basic_auth'] = [user, password]
    return cfg

def notify(cfg, title, body, label=''):
    if label:
        title = f'[{label}] {title}'
    group = f'SSH · {label}' if label else 'SSH'
    data = json.dumps({"device_key": cfg['key'], "title": title, "body": body, "group": group}).encode()
    req = request.Request(cfg['endpoint'], data=data, headers={"Content-Type": "application/json"})
    if 'basic_auth' in cfg:
        token = base64.b64encode(':'.join(cfg['basic_auth']).encode()).decode('ascii')
        req.add_header('Authorization', 'Basic ' + token)
    with opener.open(req, timeout=5) as res:
        if json.loads(res.read(8192)).get('code') != 200:
            raise ValueError()

def events(lines):
    # Only count the final Failed line: Invalid user/PAM often report the same attempt again.
    seen = OrderedDict()
    for line in lines:
        try:
            event = json.loads(line)
            msg = event['MESSAGE']
            ok = success.match(msg)
            match = ok or failure.match(msg)
            if not match:
                continue
            user, addr = match.groups()
            addr = str(ipaddress.ip_address(addr))
            when = int(event['__REALTIME_TIMESTAMP']) / 1_000_000
            tick = int(event['__MONOTONIC_TIMESTAMP']) / 1_000_000
            stamp = datetime.datetime.fromtimestamp(when).astimezone().isoformat(timespec='seconds')
        except (KeyError, TypeError, ValueError, OverflowError, OSError):
            continue
        if ok:
            yield 'SSH 登录成功', f'账号：{user}\n来源：{addr}\n时间：{stamp}'
            continue
        attempts, last = seen.pop(addr, ([], float('-inf')))
        attempts = ([t for t in attempts if tick - t <= 300] + [tick])[-5:]
        alert = len(attempts) == 5 and tick - last >= 1800
        seen[addr] = (attempts, tick if alert else last)
        # Bound state during large distributed scans; old entries may be evicted.
        if len(seen) > 4096:
            seen.popitem(last=False)
        if alert:
            yield 'SSH 疑似暴力破解', f'来源：{addr}\n5 分钟内至少失败 5 次\n时间：{stamp}'

def valid_label(value):
    return len(value) <= 40 and (not value or value.isprintable())

def host_label(path, host):
    try:
        with open(path + '.label', encoding='utf-8') as f:
            label = f.read(161).strip()
        if label and valid_label(label):
            return label
    except (OSError, UnicodeError):
        pass
    return host

def write_private(path, contents):
    with tempfile.NamedTemporaryFile(mode='w', encoding='utf-8', dir=os.path.dirname(path), delete=False) as out:
        name = out.name
        try:
            out.write(contents)
            out.flush()
            os.replace(name, path)
        finally:
            if os.path.exists(name):
                os.unlink(name)

def main(mode, path):
    if mode == 'label':
        label = sys.stdin.readline().strip()
        if not valid_label(label):
            raise ValueError()
        write_private(path + '.label', label)
        return
    if mode in ('configure', 'configure-webhook'):
        value = sys.stdin.readline().rstrip('\n')
        cfg = webhook_config(value) if mode == 'configure-webhook' else config(value, sys.stdin.readline().rstrip('\n'))
        write_private(path, json.dumps(cfg))
        return
    with open(path) as f:
        cfg = json.load(f)
    host = socket.gethostname()
    if mode == 'test':
        notify(cfg, 'SSH Bark 测试', f'主机：{host}\n推送配置可用', host_label(path, host))
        return
    if mode != 'follow':
        raise ValueError()
    proc = subprocess.Popen(['journalctl', '--follow', '--lines=0', '--output=json', '--no-pager',
                             '-u', 'ssh.service', '-u', 'sshd.service', '-u', 'ssh@*.service', '-u', 'sshd@*.service'],
                            stdout=subprocess.PIPE, text=True, encoding='utf-8', errors='replace')
    for title, body in events(proc.stdout):
        try:
            notify(cfg, title, f'主机：{host}\n{body}', host_label(path, host))
        except (ValueError, OSError, AttributeError):
            print('SSH Bark 推送失败', file=sys.stderr, flush=True)
    proc.wait()
    raise OSError()

if __name__ == '__main__':
    try:
        main(*sys.argv[1:])
    except Exception:
        # URL、推送响应和凭据都不写入终端或 journal。
        print('SSH Bark 操作失败，请检查配置、网络和服务状态。', file=sys.stderr)
        sys.exit(1)
PY
)" "$1" "$SSH_BARK_CONFIG"
}

menu_ssh_bark() {
    local status server key webhook label
    if [ "$INIT_SYS" != systemd ] || ! command -v python3 >/dev/null || ! command -v journalctl >/dev/null; then
        echo 'SSH Bark 需要 systemd、journald 和 Python 3。'
        pause
        return
    fi
    while true; do
        status=未运行
        systemctl is-active --quiet "$SSH_BARK_UNIT" && status=运行中
        menu_header 'SSH Bark 告警' '仅通知，不封禁 IP' "$status"
        menu_option 1 '配置 Bark 并启用'
        menu_option 2 '发送测试通知'
        menu_option 3 '停用告警（保留配置）'
        menu_option 4 '设置机器备注'
        menu_back
        read_menu_choice '请选择 [0-4]' || return
        case "$REPLY" in
            1)
                if [ ! -f "$PANEL_FILE" ] || ! grep -q '^ssh_bark_worker() {' "$PANEL_FILE"; then
                    echo "请先将新版 sb 安装到 $PANEL_FILE。"; pause; continue
                fi
                read -rs -p 'Bark Webhook URL（以 Device Key 结尾，不回显；留空则分开填写）：' webhook || return
                echo
                if [ -n "$webhook" ]; then
                    if ! printf '%s\n' "$webhook" | ssh_bark_worker configure-webhook; then
                        unset webhook; pause; continue
                    fi
                    unset webhook
                else
                    read -r -p 'Bark 服务地址 [https://api.day.app]：' server || return
                    read -rs -p 'Bark Device Key（不回显）：' key || return
                    echo
                    if ! printf '%s\n%s\n' "${server:-https://api.day.app}" "$key" | ssh_bark_worker configure; then
                        unset key; pause; continue
                    fi
                    unset key
                fi
                if cat > "/etc/systemd/system/$SSH_BARK_UNIT" <<EOF
[Unit]
Description=SSH login and brute-force alerts via Bark
After=network-online.target systemd-journald.service
Wants=network-online.target

[Service]
ExecStart=/bin/bash $PANEL_FILE --ssh-bark-worker
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
ProtectHome=yes
ProtectSystem=strict
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
                then
                    if systemctl daemon-reload && systemctl enable "$SSH_BARK_UNIT" && systemctl restart "$SSH_BARK_UNIT"; then
                        echo '已启用，建议用菜单 2 测试推送。'
                    else
                        echo '启用失败，请检查服务状态。'
                    fi
                else
                    echo '无法写入 SSH Bark 服务定义。'
                fi
                pause ;;
            2) ssh_bark_worker test && echo '测试推送已提交。'; pause ;;
            3)
                if [ -f "/etc/systemd/system/$SSH_BARK_UNIT" ]; then
                    systemctl disable --now "$SSH_BARK_UNIT" && echo '已停用。'
                else
                    echo '尚未配置告警。'
                fi
                pause ;;
            4)
                read -r -p '机器备注（最多 40 个字符，留空使用主机名）：' label || return
                printf '%s\n' "$label" | ssh_bark_worker label && echo '已保存，后续通知将使用此备注。'
                pause ;;
            0) return ;;
            *) menu_invalid ;;
        esac
    done
}

menu_tools() {
    local c
    while true; do
        menu_header "检测与运维"
        menu_section "网络检测"
        menu_option 1 "快速检查流媒体解锁"
        menu_option 2 "完整 IP 体检（质量 / 解锁）"
        menu_option 3 "回程路由（IPv4 / IPv6）"
        menu_section "系统维护"
        menu_option 4 "DNS 设置"
        menu_option 5 "Swap 虚拟内存"
        menu_option 6 "SSH 登录告警（Bark）"
        menu_back
        read_menu_choice "请选择 [0-6]" || return 0
        c="$REPLY"
        case "$c" in
            "") continue ;;
            1) media_check_quick; pause ;;
            2) media_check_full; pause ;;
            3) besttrace_check || : ;;
            4) menu_dns ;;
            5) menu_swap ;;
            6) menu_ssh_bark ;;
            0) return ;;
            *) menu_invalid ;;
        esac
    done
}

# ==================== Swap 管理 ====================
# 固定独立目录 + 所有权标记，只管理本面板创建的文件，不接管 /swapfile 或分区。
SB_SWAP_DIR="/var/lib/sb-swap"
SB_SWAP_FILE="$SB_SWAP_DIR/swapfile"
SB_SWAP_MARKER="$SB_SWAP_DIR/managed"
SB_SWAP_FSTAB="/etc/fstab"
SB_SWAP_PROC="/proc/swaps"
SB_SWAP_MEMINFO="/proc/meminfo"

swap_entry() {
    printf '%s none swap sw 0 0 # sb-managed-swap' "$SB_SWAP_FILE"
}

swap_active() {
    awk -v path="$SB_SWAP_FILE" 'NR > 1 && $1 == path {found=1} END {exit !found}' "$SB_SWAP_PROC"
}

swap_owned() {
    [ ! -L "$SB_SWAP_DIR" ] && [ -d "$SB_SWAP_DIR" ] && [ -O "$SB_SWAP_DIR" ] &&
        [ ! -L "$SB_SWAP_FILE" ] && [ -f "$SB_SWAP_FILE" ] &&
        [ ! -L "$SB_SWAP_MARKER" ] && [ -f "$SB_SWAP_MARKER" ] &&
        [ "$(cat "$SB_SWAP_MARKER")" = sb-managed-swap-v1 ]
}

swap_fstab_safe() {
    [ -f "$SB_SWAP_FSTAB" ] && [ ! -L "$SB_SWAP_FSTAB" ] || {
        printf 'fstab 不存在或为符号链接，拒绝自动修改。\n' >&2; return 1;
    }
    awk -v path="$SB_SWAP_FILE" -v entry="$(swap_entry)" '
        $1 == path && $0 != entry {bad=1}
        END {exit bad}
    ' "$SB_SWAP_FSTAB" || {
        printf 'fstab 中存在非本面板的同路径条目，请先人工核对。\n' >&2; return 1;
    }
}

swap_write_fstab() {
    local action="$1" tmp backup
    swap_fstab_safe || return 1
    tmp=$(mktemp "${SB_SWAP_FSTAB}.sb-tmp.XXXXXX") || return 1
    # 同目录原子替换，并保留权限；每次改动先保留可恢复的原文件。
    if ! cp -p "$SB_SWAP_FSTAB" "$tmp" || ! awk -v entry="$(swap_entry)" -v action="$action" '
        $0 != entry {print}
        END {if (action == "add") print entry}
    ' "$SB_SWAP_FSTAB" > "$tmp"; then
        rm -f "$tmp"; return 1
    fi
    backup=$(mktemp "${SB_SWAP_FSTAB}.sb-swap.bak.XXXXXX") || { rm -f "$tmp"; return 1; }
    if ! cp -p "$SB_SWAP_FSTAB" "$backup" || ! mv -f "$tmp" "$SB_SWAP_FSTAB"; then
        rm -f "$tmp"
        printf '更新 fstab 失败；备份位置：%s\n' "$backup" >&2
        return 1
    fi
    printf 'fstab 已更新，原文件备份：%s\n' "$backup"
}

swap_status() {
    local mem_tot mem_avail sw_tot sw_free
    mem_tot=$(awk '/^MemTotal:/{printf "%.0f MiB", $2/1024}' "$SB_SWAP_MEMINFO" 2>/dev/null)
    mem_avail=$(awk '/^MemAvailable:/{printf "%.0f MiB", $2/1024}' "$SB_SWAP_MEMINFO" 2>/dev/null)
    sw_tot=$(awk '/^SwapTotal:/{printf "%.0f MiB", $2/1024}' "$SB_SWAP_MEMINFO" 2>/dev/null)
    sw_free=$(awk '/^SwapFree:/{printf "%.0f MiB", $2/1024}' "$SB_SWAP_MEMINFO" 2>/dev/null)
    printf '  %b内存概况%b  总计 %s · 可用 %s\n' "$DIM" "$PLAIN" "${mem_tot:-?}" "${mem_avail:-?}"
    printf '  %bSwap概况%b  总计 %s · 空闲 %s\n' "$DIM" "$PLAIN" "${sw_tot:-?}" "${sw_free:-?}"
    local swaps
    swaps=$(awk 'NR > 1 {printf "    %s (%s, %.0f MiB, 已用 %.0f MiB)\n", $1, $2, $3/1024, $4/1024}' "$SB_SWAP_PROC" 2>/dev/null)
    if [ -n "$swaps" ]; then
        printf '  %b已启用项%b\n%s\n' "$DIM" "$PLAIN" "$swaps"
    else
        printf '  %b已启用项%b  无\n' "$DIM" "$PLAIN"
    fi
    if swap_owned; then
        local sz st
        sz="$(( $(stat -c %s "$SB_SWAP_FILE") / 1048576 ))"
        if swap_active; then st="${GREEN}已启用${PLAIN}"; else st="${YELLOW}未启用${PLAIN}"; fi
        printf '  %b面板管理%b  %s（%s MiB · %b）\n' "$DIM" "$PLAIN" "$SB_SWAP_FILE" "$sz" "$st"
    else
        printf '  %b面板管理%b  %b尚未创建（不动系统已有 Swap）%b\n' "$DIM" "$PLAIN" "$YELLOW" "$PLAIN"
    fi
}

swap_create() {
    local mb answer available fs cmd
    [ -r "$SB_SWAP_PROC" ] && [ -r "$SB_SWAP_MEMINFO" ] || {
        printf '无法读取内核 Swap/内存状态，拒绝操作。\n' >&2; return 1;
    }
    for cmd in dd df stat mkswap swapon swapoff; do
        command -v "$cmd" >/dev/null 2>&1 || {
            printf '缺少命令 %s，请先安装系统对应工具包（通常为 util-linux/coreutils）。\n' "$cmd" >&2
            return 1
        }
    done
    if [ -e "$SB_SWAP_DIR" ] || [ -L "$SB_SWAP_DIR" ]; then
        printf '目录 %s 已存在；不会覆盖。已有面板 Swap 请先删除，再重新创建。\n' "$SB_SWAP_DIR" >&2
        return 1
    fi
    swap_fstab_safe || return 1
    # 避免沿用悬空的旧持久化条目，创建过程失败时不留下开机引用。
    if awk -v path="$SB_SWAP_FILE" '$1 == path {found=1} END {exit !found}' "$SB_SWAP_FSTAB"; then
        printf 'fstab 中已有此路径条目，拒绝重复创建，请先人工核对。\n' >&2
        return 1
    fi
    read -rp "Swap 大小（MiB，128–65536；例如 1024 = 1 GiB）: " mb || return 1
    if ! [[ "$mb" =~ ^[1-9][0-9]{0,4}$ ]] || [ "$mb" -lt 128 ] || [ "$mb" -gt 65536 ]; then
        printf '请输入 128–65536 范围内的整数 MiB。\n' >&2; return 1
    fi
    fs=$(stat -f -c %T /var/lib) || return 1
    case "$fs" in
        btrfs|zfs|tmpfs|ramfs|nfs*|overlay*)
            printf '当前文件系统 %s 不支持本面板的通用 Swap 文件流程，请使用系统原生方案。\n' "$fs" >&2
            return 1 ;;
    esac
    available=$(df -Pk /var/lib | awk 'END {print $4}')
    if ! [[ "$available" =~ ^[0-9]+$ ]] || [ "$available" -lt "$((mb * 1024 + 262144))" ]; then
        printf '磁盘空间不足：创建后至少需要保留 256 MiB 可用空间。\n' >&2; return 1
    fi
    printf '将创建 %s MiB Swap：%s，并写入 fstab 开机启用。\n' "$mb" "$SB_SWAP_FILE"
    read -rp "输入 确认 继续（其他输入取消）: " answer || return 1
    [ "$answer" = 确认 ] || { printf '已取消。\n'; return 0; }
    mkdir -m 700 "$SB_SWAP_DIR" || return 1
    # 先安全建文件，避免私有数据在权限收紧前暴露；dd 确保分配实际磁盘块。
    if ! (umask 077; printf 'sb-managed-swap-v1\n' > "$SB_SWAP_MARKER" &&
        : > "$SB_SWAP_FILE" && dd if=/dev/zero of="$SB_SWAP_FILE" bs=1M count="$mb" 2>/dev/null) ||
        ! mkswap "$SB_SWAP_FILE" || ! swapon "$SB_SWAP_FILE" || ! swap_active; then
        printf '创建/启用失败（容器可能没有 swapon 权限），未修改 fstab。\n' >&2
        if swap_active; then
            printf '检测到文件仍在使用，保留文件，请人工检查。\n' >&2
        else
            rm -f "$SB_SWAP_FILE" "$SB_SWAP_MARKER"
            rmdir "$SB_SWAP_DIR"
        fi
        return 1
    fi
    if ! swap_write_fstab add; then
        printf '持久化失败，正在撤销新建 Swap。\n' >&2
        if swapoff "$SB_SWAP_FILE" && ! swap_active; then
            rm -f "$SB_SWAP_FILE" "$SB_SWAP_MARKER"
            rmdir "$SB_SWAP_DIR"
        else
            printf '停用失败，已保留 Swap 文件；本次 Swap 未保证开机启用，请人工检查。\n' >&2
        fi
        return 1
    fi
    printf '已创建并启用 %s MiB Swap，开机自动启用。\n' "$mb"
}

swap_delete() {
    local answer used available was_active=0
    [ -r "$SB_SWAP_PROC" ] && [ -r "$SB_SWAP_MEMINFO" ] || {
        printf '无法读取内核 Swap/内存状态，拒绝操作。\n' >&2; return 1;
    }
    swap_owned || { printf '未找到本面板创建的 Swap，拒绝删除其他 Swap。\n' >&2; return 1; }
    swap_fstab_safe || return 1
    if swap_active; then
        was_active=1
        used=$(awk -v path="$SB_SWAP_FILE" 'NR > 1 && $1 == path {print $4}' "$SB_SWAP_PROC")
        available=$(awk '/^MemAvailable:/ {print $2}' "$SB_SWAP_MEMINFO")
        if ! [[ "$used" =~ ^[0-9]+$ && "$available" =~ ^[0-9]+$ ]] || [ "$available" -lt "$((used + 65536))" ]; then
            printf '可用内存不足或无法可靠读取：停用前至少需覆盖 Swap 已用量并余留 64 MiB。请先释放内存。\n' >&2
            return 1
        fi
    fi
    printf '将停用并删除 %s，移除对应开机条目；不动其他 Swap。\n' "$SB_SWAP_FILE"
    read -rp "输入 确认 删除（其他输入取消）: " answer || return 1
    [ "$answer" = 确认 ] || { printf '已取消。\n'; return 0; }
    if [ "$was_active" = 1 ]; then
        if ! swapoff "$SB_SWAP_FILE" || swap_active; then
            printf '停用失败或仍在使用，文件及 fstab 均保留，未执行删除。\n' >&2; return 1
        fi
    fi
    if ! swap_write_fstab remove; then
        if [ "$was_active" = 1 ]; then
            swapon "$SB_SWAP_FILE" || printf '恢复启用失败，文件仍保留，请人工检查。\n' >&2
        fi
        return 1
    fi
    if ! rm -f "$SB_SWAP_FILE"; then
        printf 'Swap 已停用且开机条目已移除，但文件删除失败：%s\n' "$SB_SWAP_FILE" >&2
        return 1
    fi
    rm -f "$SB_SWAP_MARKER"
    rmdir "$SB_SWAP_DIR" || printf '目录中还有其他文件，已保留目录。\n' >&2
    printf '已删除本面板创建的 Swap。\n'
}

menu_swap() {
    local c
    while true; do
        menu_header "Swap 管理" "只管理本面板创建的 Swap 文件"
        swap_status
        menu_section "操作"
        menu_option 1 "添加 Swap（自定义 MiB）"
        menu_option 2 "删除本面板 Swap"
        menu_back
        read_menu_choice "请选择 [0-2]" || return 0
        c="$REPLY"
        case "$c" in
            "") continue ;;
            1) swap_create; pause ;;
            2) swap_delete; pause ;;
            0) return ;;
            *) menu_invalid ;;
        esac
    done
}

# ==================== 主菜单 ====================
show_menu() {
    local choice
    menu_header "Sing-box 管理面板" "Reality / SS2022 / 转发 / WARP  ·  ${SCRIPT_VERSION}" "$(home_status_line)"
    menu_section "代理与分流"
    menu_option 1 "节点管理（链接 / 备注 / 增删）"
    menu_option 2 "端口转发（TCP / UDP）"
    menu_option 3 "WARP / SOCKS5 / SS 出口与分流"
    menu_section "核心与配置"
    menu_option 4 "服务与核心（启停 / 更新 / 日志 / 卸载）"
    menu_option 5 "配置管理（查看 / 编辑 / 回滚）"
    menu_section "网络与系统"
    menu_option 6 "网络加速（BBR / TCP）"
    menu_option 7 "防火墙管理（UFW）"
    menu_option 8 "检测与运维"
    menu_exit
    read_menu_choice "请选择 [0-8]" || exit 0
    choice="$REPLY"
    case "$choice" in
        "") return ;;
        1) menu_nodes ;;
        2) menu_forward ;;
        3) menu_warp ;;
        4) menu_system ;;
        5) diagnose_config ;;
        6) menu_bbr ;;
        7) menu_firewall ;;
        8) menu_tools ;;
        0) exit 0 ;;
        *) menu_invalid ;;
    esac
}

# ==================== WARP 出口 ====================
# sing-box 1.11+ 将 wireguard 从 outbound 迁移为 endpoint，这里采用 endpoint 架构。
# 账号直连 Cloudflare 官方 API 免费注册（不依赖第三方注册工具）。
WARP_DEFAULT_V4="162.159.192.8"
WARP_DEFAULT_V6="2606:4700:d0::a29f:c008"
WARP_DEFAULT_PORT=2408
WARP_DNS_TAG="sb-warp-dns"
WARP_LOCAL_DNS_TAG="sb-local-dns"

_warp_decode_reserved() {
    local cid="$1" bytes
    [[ "$cid" =~ ^[A-Za-z0-9+/=]{4,8}$ ]] || { printf '[]\n'; return 0; }
    bytes=$(printf '%s' "$cid" | base64 -d 2>/dev/null | od -An -v -tu1 2>/dev/null | awk '
        { for (i = 1; i <= NF; i++) { a[++n] = $i } }
        END {
            if (n == 3) printf "[%s,%s,%s]\n", a[1], a[2], a[3]
            else print "[]"
        }
    ')
    printf '%s\n' "${bytes:-[]}"
}

_warp_extract_peer_hosts() {
    local def_v4="${WARP_DEFAULT_V4:-162.159.192.8}"
    local def_v6="${WARP_DEFAULT_V6:-2606:4700:d0::a29f:c008}"
    jq -r --arg dv4 "$def_v4" --arg dv6 "$def_v6" '
      (.config.peers[0].endpoint.v4 // "") as $raw4 |
      (.config.peers[0].endpoint.v6 // "") as $raw6 |
      ($raw4 | sub(":[0-9]+$"; "")) as $h4 |
      ($raw6 | sub("^\\["; "") | sub("\\]:[0-9]+$"; "") | sub("\\]$"; "")) as $h6 |
      (if ($h4 | test("^[0-9]+(\\.[0-9]+){3}$")) then $h4 else $dv4 end) as $v4 |
      (if ($h6 | test("^[0-9a-fA-F:]+$") and ($h6 | contains(":"))) then $h6 else $dv6 end) as $v6 |
      "\($v4)\t\($v6)"
    ' 2>/dev/null || printf '%s\t%s\n' "$def_v4" "$def_v6"
}

_warp_registration_endpoint() {
    local payload reserved peer_addr peer_port allowed_ips
    payload=$(cat)
    peer_addr="${2:-${WARP_DEFAULT_V4:-162.159.192.8}}"
    peer_port="${3:-${WARP_DEFAULT_PORT:-2408}}"
    allowed_ips="${4:-[\"0.0.0.0/0\",\"::/0\"]}"
    reserved=$(_warp_decode_reserved "$(jq -r '.config.client_id // empty' <<< "$payload" 2>/dev/null)")
    # 留足 WireGuard 封装开销，避免大包 sendmmsg: message too long。
    jq -ce --rawfile priv /dev/fd/3 --argjson reserved "$reserved" \
      --arg peer_addr "$peer_addr" --argjson peer_port "$peer_port" --argjson allowed "$allowed_ips" '
      .config.interface.addresses as $addr | .config.peers[0].public_key as $peer |
      select(($addr.v4 | strings | test("^[0-9]+(\\.[0-9]+){3}$")) and
        ($peer | strings | test("^[A-Za-z0-9+/]{43}=$"))) |
      {type: "wireguard", tag: "warp", mtu: 1280, private_key: ($priv | rtrimstr("\n")),
        address: ([$addr.v4 + "/32"] + (if ($addr.v6 // "") == "" then [] else [$addr.v6 + "/128"] end)),
        peers: [({address: $peer_addr, port: $peer_port, public_key: $peer, allowed_ips: $allowed} +
          (if ($reserved | length) == 3 then {reserved: $reserved} else {} end))]}
    ' 3<<< "$1" <<< "$payload"
}

# 用独立临时核心探测给定 warp endpoint JSON 是否可连通；经隧道内 1.1.1.1 解析以避开宿主机 DNS64/NAT64。
_warp_probe_endpoint_json() (
    local ep_json="$1" max_time="${2:-5}" work pid='' port='' i dns_ip want_v4=0 want_v6=0 ip
    [ -x "${BIN_FILE:-}" ] || exit 1
    work=$(mktemp -d) || exit 1
    chmod 700 "$work"
    trap '[ -z "$pid" ] || { kill "$pid" 2>/dev/null || :; wait "$pid" 2>/dev/null || :; }; rm -f -- "$work/config.json" "$work/core.log"; rmdir "$work"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    umask 077
    jq -e 'any(.peers[]?.allowed_ips[]?; . == "0.0.0.0/0")' <<< "$ep_json" >/dev/null 2>&1 && want_v4=1
    jq -e 'any(.peers[]?.allowed_ips[]?; . == "::/0")' <<< "$ep_json" >/dev/null 2>&1 && want_v6=1
    if [ "$want_v4" -eq 0 ] && [ "$want_v6" -eq 0 ]; then want_v4=1; want_v6=1; fi
    if [ "$want_v4" -eq 1 ]; then dns_ip="1.1.1.1"; else dns_ip="2606:4700:4700::1111"; fi
    jq -n --argjson ep "$ep_json" --arg dns_ip "$dns_ip" '
      {log:{level:"info", timestamp:false},
       dns:{servers:[{type:"udp", server:$dns_ip, detour:"warp", tag:"probe-dns"}]},
       inbounds:[{type:"mixed", tag:"probe", listen:"127.0.0.1", listen_port:0}],
       outbounds:[],
       endpoints:[$ep],
       route:{final:"warp", default_domain_resolver:"probe-dns"}}
    ' > "$work/config.json" || exit 1
    "$BIN_FILE" check -c "$work/config.json" > "$work/core.log" 2>&1 || exit 1
    "$BIN_FILE" run -c "$work/config.json" > "$work/core.log" 2>&1 &
    pid=$!
    for ((i=0; i<30; i++)); do
        port=$(sed -n 's/.*inbound\/mixed\[probe\]: tcp server started at 127\.0\.0\.1:\([0-9][0-9]*\).*/\1/p' "$work/core.log" | head -1)
        [ -z "$port" ] || break
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.1
    done
    [ -n "$port" ] && kill -0 "$pid" 2>/dev/null || exit 1
    if [ "$want_v4" -eq 1 ]; then
        ip=$(curl --silent --fail --connect-timeout 4 --max-time "$max_time" --noproxy '' \
            --proxy "socks5h://127.0.0.1:$port" "https://api4.ipify.org" 2>/dev/null) || ip=''
        if [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then exit 0; fi
    fi
    if [ "$want_v6" -eq 1 ]; then
        ip=$(curl --silent --fail --connect-timeout 4 --max-time "$max_time" --noproxy '' \
            --proxy "socks5h://127.0.0.1:$port" "https://api6.ipify.org" 2>/dev/null) || ip=''
        if [[ "$ip" == *:* && "$ip" =~ ^[0-9a-fA-F:]+$ ]]; then exit 0; fi
    fi
    exit 1
)

# 自动按本机路由与连通性挑选可用的 WARP 对端；stdout 输出: "<addr>\t<port>\t<ok|fail>"
_warp_auto_pick_peer() {
    local base_ep="$1" v4_host="${2:-${WARP_DEFAULT_V4:-162.159.192.8}}" v6_host="${3:-${WARP_DEFAULT_V6:-2606:4700:d0::a29f:c008}}" extra_ports="${4:-500}"
    local has_v4=0 has_v6=0 p cand_addr cand_port test_ep
    local cand_addrs=() cand_ports=()
    if command -v ip >/dev/null 2>&1; then
        ip -4 route get "$v4_host" >/dev/null 2>&1 && has_v4=1
        ip -6 route get "$v6_host" >/dev/null 2>&1 && has_v6=1
    else
        has_v4=1
    fi
    if [ "$has_v4" -eq 1 ]; then cand_addrs+=("$v4_host"); cand_ports+=(2408); fi
    if [ "$has_v6" -eq 1 ]; then cand_addrs+=("$v6_host"); cand_ports+=(2408); fi
    for p in $extra_ports; do
        if [ "$has_v6" -eq 1 ]; then cand_addrs+=("$v6_host"); cand_ports+=("$p"); fi
        if [ "$has_v4" -eq 1 ]; then cand_addrs+=("$v4_host"); cand_ports+=("$p"); fi
    done
    if [ "${#cand_addrs[@]}" -eq 0 ]; then
        cand_addrs=("$v4_host" "$v6_host")
        cand_ports=(2408 2408)
    fi
    local idx
    for idx in "${!cand_addrs[@]}"; do
        cand_addr="${cand_addrs[$idx]}"
        cand_port="${cand_ports[$idx]}"
        test_ep=$(jq -c --arg a "$cand_addr" --argjson p "$cand_port" \
            '.peers[0].address = $a | .peers[0].port = $p' <<< "$base_ep" 2>/dev/null) || continue
        if _warp_probe_endpoint_json "$test_ep" 5; then
            printf '%s\t%s\tok\n' "$cand_addr" "$cand_port"
            return 0
        fi
    done
    if [ "$has_v4" -eq 0 ] && [ "$has_v6" -eq 1 ]; then
        printf '%s\t2408\tfail\n' "$v6_host"
    else
        printf '%s\t2408\tfail\n' "$v4_host"
    fi
    return 1
}

# geosite 规则集（SagerNet/sing-geosite rule-set 分支，.srs 二进制，与 sbx 保持一致）
GEOSITE_BASE="https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set"
WARP_AI_RULE_TAG="geosite-ai"
WARP_AI_RULE_FILE="geosite-category-ai-chat-!cn.srs"
WARP_MEDIA_RULE_TAG="geosite-stream"
WARP_MEDIA_RULE_FILE="geosite-category-entertainment@!cn.srs"

has_warp_endpoint() {
    local c
    c=$(jq '[.endpoints[]? | select(.tag == "warp")] | length' "$CONFIG_FILE" 2>/dev/null)
    [[ "$c" =~ ^[0-9]+$ ]] && echo "$c" || echo "0"
}

get_warp_peer_summary() {
    jq -r '
      first(.endpoints[]? | select(.tag == "warp") | .peers[0]?) // empty |
      if .address == null then ""
      elif (.address | contains(":")) then "[\(.address)]:\(.port // 2408) (IPv6)"
      else "\(.address):\(.port // 2408) (IPv4)" end
    ' "$CONFIG_FILE" 2>/dev/null
}

get_warp_stack_mode() {
    jq -r --arg dns "${WARP_DNS_TAG:-sb-warp-dns}" '
      (.route.rules // []) as $r |
      ([$r | to_entries[] | select(.value.action == "resolve" and .value.server == $dns) | .key][0]) as $s |
      if $s == null then "off"
      else
        ($r[$s + 1] // {}) as $r1 | ($r[$s + 2] // {}) as $r2 |
        if $r1.ip_cidr == ["0.0.0.0/0"] and $r1.outbound == "warp" and $r2.ip_cidr == ["::/0"] and $r2.outbound == "warp" then "dual"
        elif $r1.ip_cidr == ["::/0"] and $r1.outbound == "direct" and $r2.ip_cidr == ["0.0.0.0/0"] and $r2.outbound == "warp" then "v4"
        elif $r1.ip_cidr == ["0.0.0.0/0"] and $r1.outbound == "direct" and $r2.ip_cidr == ["::/0"] and $r2.outbound == "warp" then "v6"
        else "custom" end
      end
    ' "$CONFIG_FILE" 2>/dev/null || echo "off"
}

warp_stack_mode_label() {
    case "${1:-off}" in
        off) printf '仅按分流规则' ;;
        dual) printf '双栈（IPv4 + IPv6 走 WARP）' ;;
        v4) printf '仅 IPv4（WARP v4 + 本机 v6）' ;;
        v6) printf '仅 IPv6（WARP v6 + 本机 v4）' ;;
        *) printf '自定义' ;;
    esac
}

apply_warp_stack_mode() {
    ensure_config || return 1
    local mode="${1:-off}" temp_json dns_tag="${WARP_DNS_TAG:-sb-warp-dns}" local_dns_tag="${WARP_LOCAL_DNS_TAG:-sb-local-dns}"
    if [ "$(has_warp_endpoint)" -eq 0 ]; then
        printf '%b请先添加 WARP 出口。%b\n' "$YELLOW" "$PLAIN" >&2; return 1
    fi
    case "$mode" in
        off|dual|v4|v6) ;;
        *) printf '%b无效的 WARP 接管模式：%s%b\n' "$RED" "$mode" "$PLAIN" >&2; return 1 ;;
    esac
    if [ "$mode" = v6 ] && ! jq -e 'any(.endpoints[]? | select(.tag == "warp") | .address[]?; contains(":"))' "$CONFIG_FILE" >/dev/null 2>&1; then
        printf '%b当前 WARP 出口缺少 IPv6 隧道地址，无法启用仅 IPv6 模式。%b\n' "$RED" "$PLAIN" >&2; return 1
    fi
    if [ "$mode" = v4 ] && ! jq -e 'any(.endpoints[]? | select(.tag == "warp") | .address[]?; (contains(":") | not))' "$CONFIG_FILE" >/dev/null 2>&1; then
        printf '%b当前 WARP 出口缺少 IPv4 隧道地址，无法启用仅 IPv4 模式。%b\n' "$RED" "$PLAIN" >&2; return 1
    fi
    temp_json=$(jq --arg mode "$mode" --arg wdns "$dns_tag" --arg ldns "$local_dns_tag" '
        # 先剥离已有的 WARP 全局接管规则块
        def strip_stack_rules:
          (. // []) as $r |
          ([$r | to_entries[] | select(.value.action == "resolve" and .value.server == $wdns) | .key][0]) as $s |
          if $s == null then $r
          else
            ($r | length) as $len |
            ($s + 1) as $i1 | ($s + 2) as $i2 |
            ($i1 < $len and (($r[$i1].ip_cidr == ["0.0.0.0/0"] or $r[$i1].ip_cidr == ["::/0"]) and ($r[$i1].outbound == "warp" or $r[$i1].outbound == "direct"))) as $d1 |
            ($d1 and $i2 < $len and (($r[$i2].ip_cidr == ["0.0.0.0/0"] or $r[$i2].ip_cidr == ["::/0"]) and ($r[$i2].outbound == "warp" or $r[$i2].outbound == "direct"))) as $d2 |
            [range(0; $len) as $i | select($i != $s and (($d1 and $i == $i1) | not) and (($d2 and $i == $i2) | not)) | $r[$i]]
          end;
        def cleanup_sb_dns:
          if .dns?.servers? then
            .dns.servers |= [.[] | select(.tag != $wdns)] |
            if (.dns.servers | map(.tag) == [$ldns]) and ((.dns.rules // []) | length == 0) and
               ((.dns | keys) - ["servers", "final"] | length == 0) then
              del(.dns) |
              if .route?.default_domain_resolver? == $ldns then del(.route.default_domain_resolver) else . end
            else
              if .dns.final == $wdns then .dns.final = (.dns.servers[0].tag // $ldns) else . end
            end
          else . end;
        .route = (.route // {}) |
        .route.rules = ((.route.rules // []) | strip_stack_rules) |
        if $mode == "off" then
          .endpoints |= map(if .tag == "warp" then .peers[0].allowed_ips = ["0.0.0.0/0", "::/0"] else . end) |
          cleanup_sb_dns
        else
          (if $mode == "v4" then ["0.0.0.0/0"] elif $mode == "v6" then ["::/0"] else ["0.0.0.0/0", "::/0"] end) as $allowed |
          (if $mode == "v6" then "2606:4700:4700::1111" else "1.1.1.1" end) as $dns_ip |
          (if $mode == "dual" then
             [{action:"resolve", server:$wdns}, {ip_cidr:["0.0.0.0/0"], outbound:"warp"}, {ip_cidr:["::/0"], outbound:"warp"}]
           elif $mode == "v4" then
             [{action:"resolve", server:$wdns, strategy:"prefer_ipv6"}, {ip_cidr:["::/0"], outbound:"direct"}, {ip_cidr:["0.0.0.0/0"], outbound:"warp"}]
           else
             [{action:"resolve", server:$wdns, strategy:"prefer_ipv4"}, {ip_cidr:["0.0.0.0/0"], outbound:"direct"}, {ip_cidr:["::/0"], outbound:"warp"}]
           end) as $stack_rules |
          .endpoints |= map(if .tag == "warp" then .peers[0].allowed_ips = $allowed else . end) |
          (if (.dns?.servers? // []) | length == 0 then
             .dns = {servers:[{tag:$ldns, type:"local"}, {tag:$wdns, type:"udp", server:$dns_ip, detour:"warp"}], final:$ldns} |
             if (.route.default_domain_resolver // "") == "" then .route.default_domain_resolver = $ldns else . end
           else
             .dns.servers = ([.dns.servers[] | select(.tag != $wdns)] + [{tag:$wdns, type:"udp", server:$dns_ip, detour:"warp"}])
           end) |
          .route.rules = (.route.rules + $stack_rules) |
          if (.route.final // "") == "" then .route.final = "direct" else . end
        end
    ' "$CONFIG_FILE") || return 1
    if apply_config_and_restart "$temp_json"; then
        printf '%bWARP 接管模式已切换为：%s。%b\n' "$GREEN" "$(warp_stack_mode_label "$mode")" "$PLAIN"
    else
        return 1
    fi
}

menu_warp_stack_mode() {
    ensure_config || return 1
    if [ "$(has_warp_endpoint)" -eq 0 ]; then
        printf '%b请先添加 WARP 出口。%b\n' "$YELLOW" "$PLAIN"
        return 0
    fi
    local cur choice
    cur=$(get_warp_stack_mode)
    printf '\n  %b当前模式：%b%s%b\n' "$DIM" "$BLUE" "$(warp_stack_mode_label "$cur")" "$PLAIN"
    printf '  1. 为本机添加双栈（IPv4 + IPv6 均走 WARP）\n'
    printf '  2. 为本机添加 IPv4（IPv4 走 WARP，IPv6 走本机）\n'
    printf '  3. 为本机添加 IPv6（IPv6 走 WARP，IPv4 走本机）\n'
    printf '  4. 关闭全局接管（仅按分流规则走 WARP）\n'
    read -rp '  请选择 [1-4，回车取消]: ' choice || return 0
    case "$choice" in
        '') return 0 ;;
        1) apply_warp_stack_mode dual ;;
        2) apply_warp_stack_mode v4 ;;
        3) apply_warp_stack_mode v6 ;;
        4) apply_warp_stack_mode off ;;
        *) menu_invalid ;;
    esac
}

switch_warp_peer() {
    ensure_config || return 1
    if [ "$(has_warp_endpoint)" -eq 0 ]; then
        printf '%b请先添加 WARP 出口。%b\n' "$YELLOW" "$PLAIN"
        return 0
    fi
    local cur choice new_addr='' new_port='' cur_ep picked_addr picked_port picked_status temp_json
    cur=$(get_warp_peer_summary)
    printf '\n  %b当前 WARP 对端：%b%s%b\n' "$DIM" "$BLUE" "${cur:-未知}" "$PLAIN"
    printf '  1. IPv4 对端 (%s:2408)\n' "${WARP_DEFAULT_V4:-162.159.192.8}"
    printf '  2. IPv6 对端 ([%s]:2408)（NAT 独立 IPv6 推荐）\n' "${WARP_DEFAULT_V6:-2606:4700:d0::a29f:c008}"
    printf '  3. 自动探测可用对端（IPv4 / IPv6 × 2408 / 500 / 4500 / 1701）\n'
    printf '  4. 自定义对端 IP 与端口\n'
    read -rp '  请选择 [1-4，回车取消]: ' choice || return 0
    case "$choice" in
        '') return 0 ;;
        1) new_addr="${WARP_DEFAULT_V4:-162.159.192.8}"; new_port=2408 ;;
        2) new_addr="${WARP_DEFAULT_V6:-2606:4700:d0::a29f:c008}"; new_port=2408 ;;
        3)
            cur_ep=$(jq -c 'first(.endpoints[]? | select(.tag == "warp"))' "$CONFIG_FILE" 2>/dev/null)
            printf '%b正在自动探测可用 WARP 对端...%b\n' "$BLUE" "$PLAIN"
            if IFS=$'\t' read -r picked_addr picked_port picked_status < <(_warp_auto_pick_peer "$cur_ep" "${WARP_DEFAULT_V4:-162.159.192.8}" "${WARP_DEFAULT_V6:-2606:4700:d0::a29f:c008}" "500 4500 1701"); then
                new_addr="$picked_addr"; new_port="$picked_port"
                printf '%b探测成功：%s 端口 %s%b\n' "$GREEN" "$new_addr" "$new_port" "$PLAIN"
            else
                printf '%b所有候选对端均未连通（请检查本机是否允许出站 UDP）。未修改配置。%b\n' "$YELLOW" "$PLAIN"
                return 1
            fi ;;
        4)
            read -rp '  对端 IP（IPv4 或 IPv6，回车取消）: ' new_addr || return 0
            [ -n "$new_addr" ] || return 0
            new_addr=${new_addr#\[}; new_addr=${new_addr%\]}
            read -rp '  对端端口 [默认 2408，可选 500/1701/4500]: ' new_port || return 0
            new_port=${new_port:-2408}
            if ! [[ "$new_addr" =~ ^[0-9A-Za-z.:-]+$ && "$new_port" =~ ^[0-9]{1,5}$ ]] ||
                (( 10#$new_port < 1 || 10#$new_port > 65535 )); then
                printf '%b对端地址或端口无效。%b\n' "$RED" "$PLAIN"
                return 1
            fi
            new_port=$((10#$new_port)) ;;
        *) menu_invalid; return 1 ;;
    esac
    temp_json=$(jq --arg addr "$new_addr" --argjson port "$new_port" '
        .endpoints |= map(if .tag == "warp" then .peers[0].address = $addr | .peers[0].port = $port else . end)
    ' "$CONFIG_FILE") || return 1
    if apply_config_and_restart "$temp_json"; then
        printf '%bWARP 对端已切换为：%s%b\n' "$GREEN" "$(get_warp_peer_summary)" "$PLAIN"
    fi
}

add_warp() (
    set +x
    umask 077
    local keys priv pub id payload response endpoint candidate addresses curl_flag
    local v4_host="${WARP_DEFAULT_V4:-162.159.192.8}" v6_host="${WARP_DEFAULT_V6:-2606:4700:d0::a29f:c008}"
    local peer_addr="$v4_host" peer_port="${WARP_DEFAULT_PORT:-2408}" probe_state='' allowed_ips='["0.0.0.0/0","::/0"]'
    if [ ! -x "$BIN_FILE" ]; then
        printf '%b请先安装 Sing-box。%b\n' "$RED" "$PLAIN" >&2; exit 1
    fi
    ensure_config || return 1
    if [ "$(has_warp_endpoint)" -gt 0 ]; then
        printf '%b已存在 WARP 出口，将重新注册并覆盖（保留现有分流规则）。%b\n' "$YELLOW" "$PLAIN"
        allowed_ips=$(jq -c 'first(.endpoints[]? | select(.tag == "warp") | .peers[0].allowed_ips) // ["0.0.0.0/0","::/0"]' "$CONFIG_FILE" 2>/dev/null)
        [ -n "$allowed_ips" ] || allowed_ips='["0.0.0.0/0","::/0"]'
    fi
    printf '%b正在向 Cloudflare 注册免费 WARP 账号...%b\n' "$BLUE" "$PLAIN"
    keys=$("$BIN_FILE" generate wg-keypair 2>/dev/null) || {
        printf '%b生成 WireGuard 密钥失败。%b\n' "$RED" "$PLAIN" >&2; exit 1
    }
    read -r priv pub < <(awk '/^PrivateKey:/{p=$2} /^PublicKey:/{q=$2} END{print p, q}' <<< "$keys")
    if [ -z "$priv" ] || [ -z "$pub" ]; then
        printf '%b生成 WireGuard 密钥失败。%b\n' "$RED" "$PLAIN" >&2; exit 1
    fi
    if [ -r /proc/sys/kernel/random/uuid ]; then
        read -r id < /proc/sys/kernel/random/uuid || exit 1
    else
        id=$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')
    fi
    payload=$(jq -nc --arg key "$pub" --arg id "${id//-/}" '
      {key: $key, install_id: $id, fcm_token: "", tos: (now | todateiso8601), model: "Linux", serial_number: $id, locale: "en_US"}
    ') || exit 1
    response=''
    for curl_flag in '' '-6' '-4'; do
        if response=$(curl -qfsS ${curl_flag:+"$curl_flag"} --connect-timeout 8 --max-time 20 https://api.cloudflareclient.com/v0a2158/reg \
          -H 'User-Agent: okhttp/3.12.1' -H 'CF-Client-Version: a-6.3-2158' -H 'Content-Type: application/json' --data "$payload" 2>/dev/null) && [ -n "$response" ]; then
            break
        fi
        response=''
    done
    if [ -n "$response" ] && declare -F _warp_extract_peer_hosts >/dev/null; then
        IFS=$'\t' read -r v4_host v6_host < <(_warp_extract_peer_hosts <<< "$response")
        peer_addr="$v4_host"
    fi
    if [ -z "$response" ] || ! endpoint=$(_warp_registration_endpoint "$priv" "$peer_addr" "$peer_port" "$allowed_ips" <<< "$response" 2>/dev/null); then
        printf '%bWARP 注册失败或返回缺少地址/公钥，原配置未改动。%b\n' "$RED" "$PLAIN" >&2
        exit 1
    fi
    if declare -F _warp_auto_pick_peer >/dev/null; then
        printf '%b正在探测可用 WARP 对端（IPv4 / IPv6）...%b\n' "$BLUE" "$PLAIN"
        IFS=$'\t' read -r peer_addr peer_port probe_state < <(_warp_auto_pick_peer "$endpoint" "$v4_host" "$v6_host" "500" || true)
        if [ -n "$peer_addr" ] && [ -n "$peer_port" ]; then
            endpoint=$(jq -c --arg a "$peer_addr" --argjson p "$peer_port" \
                '.peers[0].address = $a | .peers[0].port = $p' <<< "$endpoint") || exit 1
        fi
    fi
    candidate=$(jq --slurpfile ep /dev/fd/3 '
        .endpoints = ([.endpoints[]? | select(.tag != "warp")] + $ep) |
        .outbounds = [.outbounds[]? | select(.tag != "warp")]' 3<<< "$endpoint" "$CONFIG_FILE") || exit 1
    apply_config_and_restart "$candidate" || exit 1
    rm -f "$WARP_META"
    addresses=$(jq -r '.address | join(" / ")' <<< "$endpoint")
    printf '%bWARP 出口添加成功。%b\n' "$GREEN" "$PLAIN"
    printf '  出口标签 : %bwarp%b（wireguard endpoint）\n' "$BLUE" "$PLAIN"
    printf '  对端地址 : %b%s:%s%b\n' "$BLUE" "$peer_addr" "$peer_port" "$PLAIN"
    printf '  隧道地址 : %b%s%b\n' "$BLUE" "$addresses" "$PLAIN"
    if [ "$probe_state" = fail ]; then
        printf '%b提示：自动探测未连通，可在菜单中切换 WARP 对端（IPv4/IPv6/端口），或核查本机出站 UDP。%b\n' "$YELLOW" "$PLAIN"
    else
        printf '%b提示：返回菜单即可开启 AI / 流媒体分流、设置 WARP 接管模式，或按域名 / 节点分流。%b\n' "$YELLOW" "$PLAIN"
    fi
)

has_socks5_outbound() {
    jq -e 'any(.outbounds[]?; .tag == "socks5" and .type == "socks" and .version == "5")' \
        "$CONFIG_FILE" >/dev/null 2>&1
}

# stdout 只返回出口标签，菜单提示走 stderr。
choose_split_outbound() {
    local choice i tag
    local tags=() labels=()
    if [ "$(has_warp_endpoint)" -gt 0 ]; then tags+=(warp); labels+=(WARP); fi
    if has_socks5_outbound; then tags+=(socks5); labels+=(SOCKS5); fi
    # 复用现有家宽标签；不把其他自定义出站自动纳入面板管理。
    if jq -e 'any(.outbounds[]?; .tag == "isp-ss" and .type == "shadowsocks")' "$CONFIG_FILE" >/dev/null 2>&1; then
        tags+=(isp-ss); labels+=("SS 家宽")
    fi
    local extra
    while IFS= read -r extra; do
        [ -n "$extra" ] || continue
        tags+=("$extra"); labels+=("$extra")
    done < <(jq -r '.outbounds[]? | select((.type == "socks" and .version == "5" and (.tag // "" | test("^socks5-[a-zA-Z0-9_-]+$"))) or (.type == "shadowsocks" and (.tag // "" | test("^isp-ss-[a-zA-Z0-9_-]+$")))) | .tag' "$CONFIG_FILE")
    if [ "${#tags[@]}" -eq 0 ]; then
        printf '%b请先添加 WARP、SOCKS5 或 SS 家宽出口。%b\n' "$YELLOW" "$PLAIN" >&2
        return 1
    fi
    if [ "${#tags[@]}" -eq 1 ]; then printf '%s\n' "${tags[0]}"; return 0; fi
    for i in "${!tags[@]}"; do printf '  %s. %s\n' "$((i+1))" "${labels[$i]}" >&2; done
    read -rp '  选择出口（回车取消）: ' choice || return 1
    [ -n "$choice" ] || return 1
    if ! [[ "$choice" =~ ^[0-9]{1,9}$ ]] || (( 10#$choice < 1 || 10#$choice > ${#tags[@]} )); then
        menu_invalid >&2; return 1
    fi
    tag=${tags[$((10#$choice-1))]}
    printf '%s\n' "$tag"
}

add_socks5_outbound() {
    ensure_config || return 1
    local host port username password='' temp_json tag="${1:-socks5}"
    if jq -e --arg tag "$tag" 'any(.endpoints[]?; .tag == $tag) or any(.outbounds[]?; .tag == $tag and (.type != "socks" or .version != "5"))' "$CONFIG_FILE" >/dev/null; then
        printf '标签 %s 已被其他出口占用，未修改配置。\n' "$tag" >&2; return 1
    fi
    if jq -e --arg tag "$tag" 'any(.outbounds[]?; .tag == $tag)' "$CONFIG_FILE" >/dev/null; then
        printf '  当前 SOCKS5：'
        jq -r --arg tag "$tag" '.outbounds[] | select(.tag == $tag) | "\(.server) 端口 \(.server_port)"' "$CONFIG_FILE"
        printf '  重新设置会保留关联分流规则。\n'
    fi
    read -rp '  SOCKS5 地址（域名 / IP，回车取消）: ' host || return 0
    [ -n "$host" ] || return 0
    host=${host#\[}; host=${host%\]}
    read -rp '  SOCKS5 端口: ' port || return 0
    if ! [[ "$host" =~ ^[A-Za-z0-9_.:-]+$ && "$port" =~ ^[0-9]{1,5}$ ]] ||
        (( 10#$port < 1 || 10#$port > 65535 )); then
        printf '%b地址或端口无效。%b\n' "$RED" "$PLAIN"
        return 1
    fi
    read -rp '  用户名（无需认证则留空）: ' username || return 0
    if [ -n "$username" ]; then
        read -rsp '  密码（不回显）: ' password || { printf '\n'; return 0; }
        printf '\n'
        [ -n "$password" ] || { printf '%b密码不能为空。%b\n' "$RED" "$PLAIN"; return 1; }
    fi
    temp_json=$(jq --arg tag "$tag" --arg host "$host" --argjson port "$((10#$port))" \
        --rawfile username /dev/fd/3 --rawfile password /dev/fd/4 '
        ({type:"socks", tag:$tag, version:"5", server:$host, server_port:$port} +
          (if $username == "" then {} else {username:$username, password:$password} end)) as $proxy |
        if any(.outbounds[]?; .tag == $tag) then
            .outbounds |= map(if .tag == $tag then (del(.username,.password) + $proxy) else . end)
        else .outbounds = ((.outbounds // []) + [$proxy]) end
    ' "$CONFIG_FILE" 3< <(printf '%s' "$username") 4< <(printf '%s' "$password")) || return 1
    if apply_config_and_restart "$temp_json"; then
        printf '%bSOCKS5 已保存；未自动开启分流或修改默认出口。%b\n' "$GREEN" "$PLAIN"
    fi
}

has_ss_outbound() {
    jq -e 'any(.outbounds[]?; .tag == "isp-ss" and .type == "shadowsocks")' "$CONFIG_FILE" >/dev/null 2>&1
}

_ss_pct_decode() {
    local s="$1" out='' ch hex
    while [ -n "$s" ]; do
        if [[ "$s" == %[0-9A-Fa-f][0-9A-Fa-f]* ]]; then
            hex="${s:1:2}"
            [ "$hex" != "00" ] || return 1
            printf -v ch '%b' "\\x$hex"
            out+="$ch"
            s="${s:3}"
        else
            out+="${s:0:1}"
            s="${s:1}"
        fi
    done
    printf '%s' "$out"
}

_ss_b64_decode() {
    local s="$1" rem
    s="${s//-/+}"
    s="${s//_//}"
    s="${s//[[:space:]]/}"
    [ -n "$s" ] || return 1
    rem=$(( ${#s} % 4 ))
    if [ "$rem" -eq 2 ]; then s="${s}=="
    elif [ "$rem" -eq 3 ]; then s="${s}="
    elif [ "$rem" -eq 1 ]; then return 1
    fi
    printf '%s' "$s" | base64 -d 2>/dev/null | tr -d '\0'
}

# 从 stdin 解析 ss:// 链接（支持 SIP002 Base64/Base64URL、SIP022 SS2022 明文/URL编码、Legacy 全 Base64、IPv6）。
# 输出 4 行：host / port / method / password（不通过 argv 暴露密码）。
_parse_ss_uri() {
    local raw rest body query='' userinfo hostport decoded='' u_dec='' host='' port='' method='' password=''
    IFS= read -r raw || return 1
    raw="${raw//$'\r'/}"
    raw="${raw#"${raw%%[![:space:]]*}"}"
    raw="${raw%"${raw##*[![:space:]]}"}"
    [[ "$raw" == ss://* ]] || return 1
    rest="${raw#ss://}"
    rest="${rest%%#*}"
    if [[ "$rest" == *\?* ]]; then
        body="${rest%%\?*}"
        query="${rest#*\?}"
        if [[ "&$query&" == *"&plugin="* ]]; then
            local pval="${query#*plugin=}"
            pval="${pval%%&*}"
            if [ -n "$pval" ]; then
                printf '暂不支持带 plugin 参数的 SS 链接。\n' >&2
                return 2
            fi
        fi
    else
        body="$rest"
    fi
    body="${body%/}"
    if [[ "$body" == *@* ]]; then
        userinfo="${body%@*}"
        hostport="${body##*@}"
        u_dec=$(_ss_pct_decode "$userinfo") || u_dec="$userinfo"
        if [[ "$u_dec" == *:* ]] && [[ "${u_dec%%:*}" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
            method="${u_dec%%:*}"
            password="${u_dec#*:}"
        else
            decoded=$(_ss_b64_decode "$userinfo") || decoded=''
            if [[ "$decoded" != *:* ]]; then
                decoded=$(_ss_b64_decode "$u_dec") || decoded=''
            fi
            [[ "$decoded" == *:* ]] || return 1
            method="${decoded%%:*}"
            password="${decoded#*:}"
        fi
    else
        decoded=$(_ss_b64_decode "$body") || return 1
        [[ "$decoded" == *@* ]] || return 1
        userinfo="${decoded%@*}"
        hostport="${decoded##*@}"
        [[ "$userinfo" == *:* ]] || return 1
        method="${userinfo%%:*}"
        password="${userinfo#*:}"
    fi
    if [[ "$hostport" =~ ^\[([0-9A-Fa-f:.]+)\]:([0-9]{1,5})$ ]]; then
        host="${BASH_REMATCH[1]}"
        port="${BASH_REMATCH[2]}"
    elif [[ "$hostport" == *:* ]]; then
        host="${hostport%:*}"
        port="${hostport##*:}"
        [[ "$host" != *:* ]] || return 1
    else
        return 1
    fi
    if ! [[ "$host" =~ ^[A-Za-z0-9_.:-]+$ && "$port" =~ ^[0-9]{1,5}$ ]] ||
        (( 10#$port < 1 || 10#$port > 65535 )); then
        return 1
    fi
    if ! [[ "$method" =~ ^[A-Za-z0-9._-]+$ ]] || [ -z "$password" ]; then
        return 1
    fi
    if [[ "$password" == *$'\n'* || "$password" == *$'\r'* ]]; then
        return 1
    fi
    printf '%s\n%s\n%s\n%s\n' "$host" "$((10#$port))" "$method" "$password"
}

add_ss_outbound() {
    ensure_config || return 1
    local host port method password choice temp_json parsed rc tag="${1:-isp-ss}"
    if jq -e --arg tag "$tag" 'any(.endpoints[]?; .tag == $tag) or any(.outbounds[]?; .tag == $tag and .type != "shadowsocks")' "$CONFIG_FILE" >/dev/null; then
        printf '标签 %s 已被其他出口占用，未修改配置。\n' "$tag" >&2; return 1
    fi
    jq -r --arg tag "$tag" '.outbounds[]? | select(.tag == $tag) | "当前 SS：\(.server):\(.server_port) [\(.method)]；更新保留分流规则。"' "$CONFIG_FILE"
    read -rp '  SS 链接（ss://...）或地址（域名 / IP，回车取消）: ' host || return 0
    host="${host//$'\r'/}"
    host="${host#"${host%%[![:space:]]*}"}"
    host="${host%"${host##*[![:space:]]}"}"
    [ -n "$host" ] || return 0
    if [[ "$host" == ss://* ]]; then
        if ! declare -F _parse_ss_uri >/dev/null; then
            printf 'SS 链接解析器不可用。\n' >&2; return 1
        fi
        rc=0
        parsed=$(_parse_ss_uri <<< "$host") || rc=$?
        if [ "$rc" -ne 0 ]; then
            [ "$rc" -eq 2 ] || printf 'SS 链接格式无效，请检查后重试。\n' >&2
            return 1
        fi
        {
            IFS= read -r host
            IFS= read -r port
            IFS= read -r method
            IFS= read -r password
        } <<< "$parsed"
        printf '  已解析：%s:%s [%s]\n' "$host" "$port" "$method"
    else
        host=${host#\[}; host=${host%\]}
        read -rp '  SS 家宽端口: ' port || return 0
        if ! [[ "$host" =~ ^[A-Za-z0-9_.:-]+$ && "$port" =~ ^[0-9]{1,5}$ ]] ||
            (( 10#$port < 1 || 10#$port > 65535 )); then
            printf '地址或端口无效。\n' >&2; return 1
        fi
        printf '  1. 2022-blake3-aes-128-gcm\n  2. 2022-blake3-aes-256-gcm\n  3. 2022-blake3-chacha20-poly1305\n  4. aes-128-gcm\n  5. aes-256-gcm\n  6. chacha20-ietf-poly1305\n'
        read -rp '  加密方式 [默认 1，须与家宽服务端一致]: ' choice || return 0
        case "${choice:-1}" in
            1) method=2022-blake3-aes-128-gcm ;;
            2) method=2022-blake3-aes-256-gcm ;;
            3) method=2022-blake3-chacha20-poly1305 ;;
            4) method=aes-128-gcm ;;
            5) method=aes-256-gcm ;;
            6) method=chacha20-ietf-poly1305 ;;
            *) printf '加密方式无效。\n' >&2; return 1 ;;
        esac
        read -rsp '  SS 密钥 / 密码（不回显）: ' password || { printf '\n'; return 0; }
        printf '\n'
        [ -n "$password" ] || { printf '密钥 / 密码不能为空。\n' >&2; return 1; }
    fi
    # 密钥不通过 argv 传递；由核心校验 SS2022 密钥长度与配置兼容性。
    temp_json=$(jq --arg tag "$tag" --arg host "$host" --argjson port "$((10#$port))" --arg method "$method" \
        --rawfile password /dev/fd/3 '
        {type:"shadowsocks",tag:$tag,server:$host,server_port:$port,method:$method,password:$password} as $proxy |
        if any(.outbounds[]?; .tag == $tag) then
            .outbounds |= map(if .tag == $tag then (. + $proxy) else . end)
        else .outbounds = ((.outbounds // []) + [$proxy]) end
    ' "$CONFIG_FILE" 3< <(printf '%s' "$password")) || return 1
    if apply_config_and_restart "$temp_json"; then
        printf 'SS 出口已保存（%s）；未自动开启分流或修改默认出口。\n' "$tag"
    else return 1; fi
}

delete_ss_outbound() {
    ensure_config || return 1
    local temp_json
    has_ss_outbound || { printf '尚未设置 SS 家宽出口。\n' >&2; return 1; }
    if jq -e '.route.final == "isp-ss"' "$CONFIG_FILE" >/dev/null; then
        printf 'SS 家宽是默认出口，请先手动调整默认出口再删除。\n' >&2; return 1
    fi
    temp_json=$(config_without_split_outbound isp-ss) || return 1
    if apply_config_and_restart "$temp_json"; then
        printf 'SS 家宽出口及指向它的分流规则已删除。\n'
    else return 1; fi
}

add_warp_node_route() {
    ensure_config || return 1
    local real_idx selected outbound temp_json
    outbound=$(choose_split_outbound) || return 0
    real_idx=$(prompt_delete_index "要全部走 ${outbound^^} 的节点" node)
    [ -z "$real_idx" ] && return
    selected=$(inbound_field "$real_idx" "tag")
    [ -n "$selected" ] || return 1

    temp_json=$(jq --arg tag "$selected" --arg to "$outbound" --arg wdns "${WARP_DNS_TAG:-sb-warp-dns}" '
        .route.rules |= (
          [(. // [])[] | select((.outbound // "" | test("^(warp|socks5|isp-ss|socks5-[A-Za-z0-9_-]+|isp-ss-[A-Za-z0-9_-]+)$") | not) or
            ((.inbound != [$tag] and .inbound != $tag) or ((keys - ["inbound","outbound","action"]) | length > 0)))] |
          ((map((.action == "resolve" and .server == $wdns) or (.outbound != null and (if has("inbound") then (keys - ["inbound","outbound","action"] | length == 0) else true end))) | index(true)) // length) as $i |
          .[:$i] + [{inbound:[$tag],outbound:$to}] + .[$i:])
    ' "$CONFIG_FILE") || return 1
    if apply_config_and_restart "$temp_json"; then
        echo -e "${GREEN}节点 [$(node_display_name "$selected")] 已设置为全部走 ${outbound^^}。${PLAIN}"
    fi
}

add_warp_route() {
    ensure_config || return 1
    local outbound doms
    outbound=$(choose_split_outbound) || return 0
    read -rp "  输入要走 ${outbound^^} 的域名后缀（逗号分隔，如 openai.com,claude.ai，回车取消）: " doms || return 0
    [[ -z "$doms" ]] && { echo -e "  ${YELLOW}已取消。${PLAIN}"; return 0; }
    local arr
    arr=$(printf '%s' "$doms" | tr ',' '\n' | sed 's/^ *//;s/ *$//' | grep -v '^$' | jq -R . | jq -cs .)
    if [[ "$arr" == "[]" || -z "$arr" ]]; then
        echo -e "${RED}域名解析为空。${PLAIN}"; return
    fi
    local temp_json
    temp_json=$(jq --argjson doms "$arr" --arg to "$outbound" --arg wdns "${WARP_DNS_TAG:-sb-warp-dns}" '
        def same_domains: (.outbound // "" | test("^(warp|socks5|isp-ss|socks5-[A-Za-z0-9_-]+|isp-ss-[A-Za-z0-9_-]+)$")) and
          ((keys - ["domain_suffix","outbound","action"]) | length == 0) and
          (([.domain_suffix? | if type == "array" then .[] else strings end] | unique) == ($doms | unique));
        .route.rules |= ((. // []) |
          if any(.[]; same_domains) then map(if same_domains then .outbound = $to else . end)
          else
            ([to_entries[] | select(.value.action == "resolve" and .value.server == $wdns) | .key][0] // length) as $s |
            .[:$s] + [{domain_suffix:$doms,outbound:$to}] + .[$s:]
          end)' "$CONFIG_FILE") || return 1
    if apply_config_and_restart "$temp_json"; then
        echo -e "${GREEN}已设置分流规则：$doms -> ${outbound^^}${PLAIN}"
    fi
}

add_scoped_split_rule() {
    ensure_config || return 1
    local idx tag choice outbound domains='[]' raw preset='' file='' candidate yn
    idx=$(prompt_delete_index '要设置专属规则的节点' node) || return 1
    [ -n "$idx" ] || return 0
    tag=$(inbound_field "$idx" tag) || return 1
    [ -n "$tag" ] || return 1
    printf '  1. 自定义域名后缀\n  2. AI 规则集\n  3. 流媒体规则集\n'
    read -rp '  选择规则 [1-3，回车取消]: ' choice || return 0
    case "$choice" in
        1) read -rp '  域名后缀（逗号分隔，回车取消）: ' raw || return 0
           [ -n "$raw" ] || return 0
           domains=$(jq -nce --arg raw "$raw" '$raw | split(",") | map(gsub("^\\s+|\\s+$"; "") | ascii_downcase | ltrimstr(".")) | unique | select(length>0 and all(.[]; length<=253 and test("^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$")))') || { printf '  域名后缀无效。\n' >&2; return 1; } ;;
        2) preset=sb-node-ai; file="$WARP_AI_RULE_FILE" ;;
        3) preset=sb-node-media; file="$WARP_MEDIA_RULE_FILE" ;;
        '') return 0 ;;
        *) menu_invalid; return 1 ;;
    esac
    outbound=$(choose_split_outbound) || return 0
    printf '  %s → %s\n' "$(node_display_name "$tag")" "$outbound"
    read -rp '  保存规则并重启 Sing-box？[y/N]: ' yn || return 0
    [[ "$yn" =~ ^[Yy]$ ]] || return 0
    candidate=$(jq --arg tag "$tag" --arg to "$outbound" --arg preset "$preset" \
        --arg url "${GEOSITE_BASE}/${file}" --argjson doms "$domains" --arg wdns "${WARP_DNS_TAG:-sb-warp-dns}" '
        def managed: (.outbound // "" | test("^(warp|socks5|isp-ss|socks5-[A-Za-z0-9_-]+|isp-ss-[A-Za-z0-9_-]+)$"));
        ({inbound:[$tag],action:"route",outbound:$to} +
          (if $preset == "" then {domain_suffix:$doms} else {rule_set:$preset} end)) as $rule |
        def same: managed and (.inbound == [$tag] or .inbound == $tag) and
          (if $preset != "" then .rule_set == $preset and (keys - ["inbound","action","outbound","rule_set"] | length == 0)
           else (.domain_suffix | if type == "array" then sort | unique else [.] end) == $doms and (keys - ["inbound","action","outbound","domain_suffix"] | length == 0) end);
        if $preset != "" and (any(.route.rule_set[]?; .tag == $preset) | not) then
          .http_clients = ((.http_clients // []) | if any(.[]; .tag == "rs-http") then . else . + [{tag:"rs-http"}] end) |
          .route.rule_set += [{tag:$preset,type:"remote",format:"binary",url:$url,http_client:"rs-http"}]
        else . end |
        .route.rules |= ((. // []) |
          if any(.[]; same) then map(if same then $rule else . end)
          else
            (first(to_entries[] | select(.value as $v |
                ($v.action == "resolve" and $v.server == $wdns) or
                ($v.outbound != null and ((($v.inbound // []) | length) == 0 or
                 ($v | keys - ["inbound","action","outbound"] | length) == 0))) | .key) // length) as $i |
            .[:$i] + [$rule] + .[$i:]
          end)
    ' "$CONFIG_FILE") || return 1
    apply_config_and_restart "$candidate" || return 1
    printf '  节点专属规则已保存。\n'
}

split_ruleset_outbound() {
    jq -r --arg t "$1" '
      first(.route.rules[]? | select((.outbound // "" | test("^(warp|socks5|isp-ss|socks5-[A-Za-z0-9_-]+|isp-ss-[A-Za-z0-9_-]+)$")) and
        (.rule_set == $t or ((.rule_set | type) == "array" and (.rule_set | index($t)) != null))) | .outbound)
    ' "$CONFIG_FILE" 2>/dev/null
}

has_warp_ruleset() {
    [ "$(split_ruleset_outbound "$1")" = warp ]
}

# 开关式管理 WARP 远程规则集（与 sbx 一致）；参数：tag 名称 .srs文件名 [旧tag...]
toggle_warp_ruleset() {
    local r_tag="$1" r_name="$2" r_file="$3"
    shift 3
    local legacy_json='[]'
    if [ "$#" -gt 0 ]; then
        legacy_json=$(printf '%s\n' "$@" | jq -R . | jq -cs .)
    fi
    local temp_json outbound current
    outbound=$(choose_split_outbound) || return 0
    current=$(split_ruleset_outbound "$r_tag")
    if [ -n "$current" ] && [ "$current" != "$outbound" ]; then
        temp_json=$(jq --arg t "$r_tag" --arg from "$current" --arg to "$outbound" '
          .route.rules |= map(if .outbound == $from and
            (.rule_set == $t or ((.rule_set | type) == "array" and (.rule_set | index($t)) != null))
            then .outbound = $to else . end)' "$CONFIG_FILE") || return 1
        if apply_config_and_restart "$temp_json"; then
            printf '%b%s 已切换 -> %s。%b\n' "$GREEN" "$r_name" "${outbound^^}" "$PLAIN"
        fi
    elif [ -n "$current" ]; then
        temp_json=$(jq --arg t "$r_tag" --argjson legacy "$legacy_json" '
          ($legacy + [$t]) as $drop |
          .route = (.route // {}) |
          .route.rule_set = [.route.rule_set[]? | select(.tag as $x | ($drop | index($x)) == null)] |
          .route.rules = [.route.rules[]? | select(
            (.outbound // "" | test("^(warp|socks5|isp-ss|socks5-[A-Za-z0-9_-]+|isp-ss-[A-Za-z0-9_-]+)$") | not) or (
              .rule_set as $rs |
              (($rs | type) != "string" or ($drop | index($rs)) == null) and
              (($rs | type) != "array" or (all($rs[]; . as $x | ($drop | index($x)) == null)))
            )
          )]
        ' "$CONFIG_FILE") || return 1
        if apply_config_and_restart "$temp_json"; then
            printf '%b%s 已关闭。%b\n' "$GREEN" "$r_name" "$PLAIN"
        fi
    else
        temp_json=$(jq --arg t "$r_tag" --arg to "$outbound" --arg url "${GEOSITE_BASE}/${r_file}" --argjson legacy "$legacy_json" --arg wdns "${WARP_DNS_TAG:-sb-warp-dns}" '
          ($legacy + [$t]) as $drop |
          # sing-box 1.14+: 以 http_clients + default_http_client 代替已弃用的 download_detour
          .http_clients = ((.http_clients // []) + [{"tag":"rs-http"}] | group_by(.tag) | map(.[0])) |
          .route = (.route // {}) |
          .route.default_http_client = "rs-http" |
          .route.rule_set = (
            [.route.rule_set[]? | select(.tag as $x | ($drop | index($x)) == null) | del(.download_detour)] +
            [{"tag": $t, "type": "remote", "format": "binary", "url": $url}]
          ) |
          .route.rules = (
            [.route.rules[]? | select(
              (.outbound // "" | test("^(warp|socks5|isp-ss|socks5-[A-Za-z0-9_-]+|isp-ss-[A-Za-z0-9_-]+)$") | not) or (
                .rule_set as $rs |
                (($rs | type) != "string" or ($drop | index($rs)) == null) and
                (($rs | type) != "array" or (all($rs[]; . as $x | ($drop | index($x)) == null)))
              )
            )] |
            ([to_entries[] | select(.value.action == "resolve" and .value.server == $wdns) | .key][0] // length) as $s |
            .[:$s] + [{"action": "route", "rule_set": $t, "outbound": $to}] + .[$s:]
          )
        ' "$CONFIG_FILE") || return 1
        if apply_config_and_restart "$temp_json"; then
            printf '%b%s 已开启 -> %s（%s）。%b\n' "$GREEN" "$r_name" "${outbound^^}" "$r_file" "$PLAIN"
            printf '%b首次启动会自动下载规则集，默认每 24 小时自动更新。%b\n' "$YELLOW" "$PLAIN"
        fi
    fi
}

add_warp_ai() {
    ensure_config || return 1
    toggle_warp_ruleset "$WARP_AI_RULE_TAG" "AI 分流" "$WARP_AI_RULE_FILE" \
        geosite-category-ai-!cn geosite-openai geosite-anthropic
}

add_warp_media() {
    ensure_config || return 1
    toggle_warp_ruleset "$WARP_MEDIA_RULE_TAG" "流媒体分流" "$WARP_MEDIA_RULE_FILE" \
        geosite-netflix geosite-disney geosite-hbo geosite-youtube \
        geosite-primevideo geosite-tiktok geosite-spotify geosite-hulu
}

count_split_rules() {
    jq --arg wdns "${WARP_DNS_TAG:-sb-warp-dns}" '
      (.route.rules // []) as $r |
      ([$r | to_entries[] | select(.value.action == "resolve" and .value.server == $wdns) | .key][0]) as $s |
      [range(0; ($r | length)) as $i |
       select(($s == null or ($i != $s and $i != ($s + 1) and $i != ($s + 2))) and
              ($r[$i].outbound // "" | test("^(warp|socks5|isp-ss|socks5-[A-Za-z0-9_-]+|isp-ss-[A-Za-z0-9_-]+)$")))] | length
    ' "$CONFIG_FILE" 2>/dev/null
}

view_warp_rules() {
    ensure_config || return 1
    local n mode=''
    n=$(count_split_rules)
    echo -e "\n  ${CYAN}▌ WARP / SOCKS5 / SS 分流规则（共 ${n:-0} 条）${PLAIN}"
    if [ "${n:-0}" -eq 0 ]; then
        echo -e "  ${YELLOW}暂无规则，可在分流菜单中开启规则集或添加自定义规则。${PLAIN}"
    else
        jq -r --arg wdns "${WARP_DNS_TAG:-sb-warp-dns}" '
          (.route.rules // []) as $r |
          ([$r | to_entries[] | select(.value.action == "resolve" and .value.server == $wdns) | .key][0]) as $s |
          [range(0; ($r | length)) as $i |
           select(($s == null or ($i != $s and $i != ($s + 1) and $i != ($s + 2))) and
                  ($r[$i].outbound // "" | test("^(warp|socks5|isp-ss|socks5-[A-Za-z0-9_-]+|isp-ss-[A-Za-z0-9_-]+)$"))) | $r[$i]]
          | to_entries[]
          | .value as $item
          | ([
              (if ($item.inbound?       // null) != null then "入站: "     + (($item.inbound       | if type == "array" then join(",") else tostring end)) else empty end),
              (if ($item.rule_set?      // null) != null then "规则集: "   + (($item.rule_set      | if type == "array" then join(",") else tostring end)) else empty end),
              (if ($item.domain_suffix? // null) != null then "域名后缀: " + (($item.domain_suffix | if type == "array" then join(",") else tostring end)) else empty end),
              (if ($item.domain?        // null) != null then "域名: "     + (($item.domain        | if type == "array" then join(",") else tostring end)) else empty end),
              (if ($item.domain_keyword? // null) != null then "关键词: "   + (($item.domain_keyword | if type == "array" then join(",") else tostring end)) else empty end),
              (if ($item.ip_cidr?       // null) != null then "IP: "       + (($item.ip_cidr       | if type == "array" then join(",") else tostring end)) else empty end)
            ] | map(select(. != "")) | join("  |  ")) as $detail
          | "  [\(.key + 1)] " + (if $detail == "" then "全部流量" else $detail end) + " -> \($item.outbound | ascii_upcase)"
        ' "$CONFIG_FILE"
    fi
    if declare -F get_warp_stack_mode >/dev/null && [ "$(has_warp_endpoint)" -gt 0 ]; then
        mode=$(get_warp_stack_mode)
        if [ "$mode" != off ]; then
            printf '  [全局接管] %s（在菜单「设置 WARP 接管模式」中切换）\n' "$(warp_stack_mode_label "$mode")"
        fi
    fi
}

delete_warp_rule() {
    ensure_config || return 1
    local n
    n=$(count_split_rules)
    if [ "${n:-0}" -eq 0 ]; then
        echo -e "${YELLOW}暂无 WARP / SOCKS5 / SS 分流规则。${PLAIN}"; return
    fi
    view_warp_rules
    declare -F ui_subrule >/dev/null && ui_subrule
    local idx
    read -rp "  输入要删除的规则序号 (0 或回车取消): " idx || return 0
    [[ -z "$idx" || "$idx" == "0" ]] && return 0
    if ! [[ "$idx" =~ ^[0-9]{1,9}$ ]] || (( 10#$idx < 1 || 10#$idx > n )); then
        echo -e "${RED}无效序号！${PLAIN}"; return
    fi
    local abs
    abs=$(jq --argjson k "$((10#$idx-1))" --arg wdns "${WARP_DNS_TAG:-sb-warp-dns}" '
      (.route.rules // []) as $r |
      ([$r | to_entries[] | select(.value.action == "resolve" and .value.server == $wdns) | .key][0]) as $s |
      [range(0; ($r | length)) as $i |
       select(($s == null or ($i != $s and $i != ($s + 1) and $i != ($s + 2))) and
              ($r[$i].outbound // "" | test("^(warp|socks5|isp-ss|socks5-[A-Za-z0-9_-]+|isp-ss-[A-Za-z0-9_-]+)$"))) | $i][$k]
    ' "$CONFIG_FILE") || return 1
    local temp_json
    temp_json=$(jq --argjson i "$abs" --arg ai "$WARP_AI_RULE_TAG" --arg media "$WARP_MEDIA_RULE_TAG" '
      .route.rules |= (.[:$i] + .[$i+1:]) |
      if .route.rule_set then
        ([.route.rules[]?.rule_set? | if type == "array" then .[] else . end] | map(strings)) as $used |
        .route.rule_set |= [.[] | select(
          .tag as $x | ($x != $ai and $x != $media) or (($used | index($x)) != null)
        )]
      else . end' "$CONFIG_FILE") || return 1
    if apply_config_and_restart "$temp_json"; then
        echo -e "${GREEN}已删除第 $idx 条分流规则。${PLAIN}"
    fi
}

delete_warp() {
    ensure_config || return 1
    if [ "$(has_warp_endpoint)" -eq 0 ]; then
        echo -e "${YELLOW}当前没有 WARP 出口。${PLAIN}"; return
    fi
    local temp_json
    temp_json=$(config_without_split_outbound warp) || return 1
    if apply_config_and_restart "$temp_json"; then
        rm -f "$WARP_META"
        printf '%bWARP 出口已删除（含指向 warp 的路由规则与规则集）。%b\n' "$GREEN" "$PLAIN"
    fi
}

config_without_split_outbound() {
    jq --arg to "$1" --arg ai "$WARP_AI_RULE_TAG" --arg media "$WARP_MEDIA_RULE_TAG" \
       --arg wdns "${WARP_DNS_TAG:-sb-warp-dns}" --arg ldns "${WARP_LOCAL_DNS_TAG:-sb-local-dns}" '
        if $to == "warp" then
          .endpoints |= map(select(.tag != $to)) |
          if .route.rules then
            (.route.rules) as $r |
            ([$r | to_entries[] | select(.value.action == "resolve" and .value.server == $wdns) | .key][0]) as $s |
            if $s != null then
              ($r | length) as $len |
              ($s + 1) as $i1 | ($s + 2) as $i2 |
              ($i1 < $len and (($r[$i1].ip_cidr == ["0.0.0.0/0"] or $r[$i1].ip_cidr == ["::/0"]) and ($r[$i1].outbound == "warp" or $r[$i1].outbound == "direct"))) as $d1 |
              ($d1 and $i2 < $len and (($r[$i2].ip_cidr == ["0.0.0.0/0"] or $r[$i2].ip_cidr == ["::/0"]) and ($r[$i2].outbound == "warp" or $r[$i2].outbound == "direct"))) as $d2 |
              .route.rules = [range(0; $len) as $i | select($i != $s and (($d1 and $i == $i1) | not) and (($d2 and $i == $i2) | not)) | $r[$i]]
            else . end
          else . end |
          if .dns?.servers? then
            .dns.servers |= [.[] | select(.tag != $wdns)] |
            if (.dns.servers | map(.tag) == [$ldns]) and ((.dns.rules // []) | length == 0) and
               ((.dns | keys) - ["servers", "final"] | length == 0) then
              del(.dns) |
              if .route?.default_domain_resolver? == $ldns then del(.route.default_domain_resolver) else . end
            else
              if .dns.final == $wdns then .dns.final = (.dns.servers[0].tag // $ldns) else . end
            end
          else . end
        else .outbounds |= map(select(.tag != $to)) end |
        if .route.rules then .route.rules |= map(select(.outbound != $to)) else . end |
        if .route.rule_set then
          ([.route.rules[]?.rule_set? | if type == "array" then .[] else . end] | map(strings)) as $used |
          .route.rule_set |= map(select(.tag as $x | ($x != $ai and $x != $media) or (($used | index($x)) != null)))
        else . end' "$CONFIG_FILE"
}

delete_socks5_outbound() {
    local temp_json
    has_socks5_outbound || { printf '  尚未设置 SOCKS5 出口。\n'; return 1; }
    temp_json=$(config_without_split_outbound socks5) || return 1
    if apply_config_and_restart "$temp_json"; then
        printf '%bSOCKS5 出口及其分流规则已删除。%b\n' "$GREEN" "$PLAIN"
    fi
}

# 用独立临时核心测试指定出口；端口由系统分配，不改生产配置/路由。
probe_split_outbound() (
    local tag="$1" label="$2" work pid='' port='' ip family host i result='' families='4 6' dns_ip=''
    work=$(mktemp -d) || return 1
    chmod 700 "$work"
    trap '[ -z "$pid" ] || { kill "$pid" 2>/dev/null || :; wait "$pid" 2>/dev/null || :; }; rm -f -- "$work/config.json" "$work/core.log"; rmdir "$work"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    umask 077
    if [ "$tag" = warp ]; then
        local want_v4=0 want_v6=0
        jq -e 'any(.endpoints[]? | select(.tag == "warp") | .peers[]?.allowed_ips[]?; . == "0.0.0.0/0")' "$CONFIG_FILE" >/dev/null 2>&1 && want_v4=1
        jq -e 'any(.endpoints[]? | select(.tag == "warp") | .peers[]?.allowed_ips[]?; . == "::/0")' "$CONFIG_FILE" >/dev/null 2>&1 && want_v6=1
        if [ "$want_v4" -eq 0 ] && [ "$want_v6" -eq 0 ]; then want_v4=1; want_v6=1; fi
        families=''
        [ "$want_v4" -eq 1 ] && families="${families} 4"
        [ "$want_v6" -eq 1 ] && families="${families} 6"
        if [ "$want_v4" -eq 1 ]; then dns_ip="1.1.1.1"; else dns_ip="2606:4700:4700::1111"; fi
        jq --arg tag "$tag" --arg dns_ip "$dns_ip" '
          {log:{level:"info", timestamp:false},
           dns:{servers:[{type:"udp", server:$dns_ip, detour:$tag, tag:"probe-dns"}]},
           inbounds:[{type:"mixed",tag:"probe",listen:"127.0.0.1",listen_port:0}],
           outbounds:[],
           endpoints:[.endpoints[]? | select(.tag == $tag)],
           route:{final:$tag,default_domain_resolver:"probe-dns"}}
        ' "$CONFIG_FILE" > "$work/config.json" || return 1
    else
        jq --arg tag "$tag" '
          {log:{level:"info", timestamp:false},
           dns:{servers:[{type:"local",tag:"probe-local"}]},
           inbounds:[{type:"mixed",tag:"probe",listen:"127.0.0.1",listen_port:0}],
           outbounds:[.outbounds[]? | select(.tag == $tag) | .domain_resolver = "probe-local"],
           endpoints:[.endpoints[]? | select(.tag == $tag)],
           route:{final:$tag,default_domain_resolver:"probe-local"}}
        ' "$CONFIG_FILE" > "$work/config.json" || return 1
    fi
    if ! "$BIN_FILE" check -c "$work/config.json" > "$work/core.log" 2>&1; then
        return 1
    fi
    "$BIN_FILE" run -c "$work/config.json" > "$work/core.log" 2>&1 &
    pid=$!
    for ((i=0; i<30; i++)); do
        port=$(sed -n 's/.*inbound\/mixed\[probe\]: tcp server started at 127\.0\.0\.1:\([0-9][0-9]*\).*/\1/p' "$work/core.log" | head -1)
        [ -z "$port" ] || break
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.1
    done
    if [ -z "$port" ] || ! kill -0 "$pid" 2>/dev/null; then
        return 1
    fi
    for family in $families; do
        host="api${family}.ipify.org"
        ip=$(curl --silent --fail --connect-timeout 5 --max-time 10 --noproxy '' \
            --proxy "socks5h://127.0.0.1:$port" "https://$host" 2>/dev/null) || ip=''
        if [[ "$family" == 4 && "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] ||
            [[ "$family" == 6 && "$ip" == *:* && "$ip" =~ ^[0-9a-fA-F:]+$ ]]; then
            if [ "$family" == 4 ]; then
                result="${result} IP: $ip"
            else
                result="${result} IPV6: $ip"
            fi
        fi
    done
    if [ -n "$result" ]; then printf '  %s%s\n' "$label" "$result"; fi
)

view_split_exit_ips() {
    if has_socks5_outbound; then
        probe_split_outbound socks5 S5 || :
    fi
    if [ "$(has_warp_endpoint)" -gt 0 ]; then
        probe_split_outbound warp WARP || :
    fi
    if has_ss_outbound; then
        probe_split_outbound isp-ss SS || :
    fi
    # 额外出口不在每次打开菜单时串行探测，避免一个离线出口拖慢整个面板。
    return 0
}

view_warp() {
    ensure_config || return 1
    if [ "$(has_warp_endpoint)" -eq 0 ]; then
        echo -e "${YELLOW}当前没有 WARP 出口。${PLAIN}"; return
    fi
    echo -e "\n  ${CYAN}▌ WARP 出口 (wireguard endpoint)${PLAIN}"
    jq '.endpoints[] | select(.tag == "warp")' "$CONFIG_FILE"
    local rc mode peer_info
    peer_info=$(get_warp_peer_summary)
    mode=$(get_warp_stack_mode)
    rc=$(jq --arg wdns "${WARP_DNS_TAG:-sb-warp-dns}" '
      (.route.rules // []) as $r |
      ([$r | to_entries[] | select(.value.action == "resolve" and .value.server == $wdns) | .key][0]) as $s |
      [range(0; ($r | length)) as $i |
       select(($s == null or ($i != $s and $i != ($s + 1) and $i != ($s + 2))) and ($r[$i].outbound? // "") == "warp")] | length
    ' "$CONFIG_FILE" 2>/dev/null)
    echo -e "  当前对端地址: ${BLUE}${peer_info:-未知}${PLAIN}"
    echo -e "  当前接管模式: ${BLUE}$(warp_stack_mode_label "$mode")${PLAIN}"
    echo -e "  指向 warp 的分流规则数: ${BLUE}${rc:-0}${PLAIN}"
    [ -f "$WARP_META" ] && echo -e "  账号元数据: $WARP_META"
}

manage_warp_rules() {
    ensure_config || return 1
    local n
    n=$(count_split_rules)
    if [ "${n:-0}" -eq 0 ]; then
        view_warp_rules
        pause
        return 0
    fi
    delete_warp_rule
    pause
}

menu_warp_manage() {
    local c yn peer_info stack_lbl
    if [ "$(has_warp_endpoint)" -eq 0 ]; then
        add_warp
        pause
        return 0
    fi
    while true; do
        [ "$(has_warp_endpoint)" -gt 0 ] || return 0
        peer_info=$(get_warp_peer_summary)
        stack_lbl=$(warp_stack_mode_label "$(get_warp_stack_mode)")
        menu_header "WARP 管理" "" "${peer_info:-未知} · ${stack_lbl}"
        menu_option 1 "接管模式（双栈 / 仅 IPv4 / 仅 IPv6 / 关闭）"
        menu_option 2 "切换对端（IPv4 / IPv6 / 端口）"
        menu_option 3 "重新注册 WARP 出口"
        menu_option 4 "查看配置详情"
        menu_option 5 "删除 WARP 出口及关联规则"
        menu_back
        read_menu_choice "请选择 [0-5]" || return 0
        c="$REPLY"
        case "$c" in
            "") continue ;;
            1) menu_warp_stack_mode; pause ;;
            2) switch_warp_peer; pause ;;
            3) add_warp; pause ;;
            4) view_warp; pause ;;
            5) read -rp "  确认删除 WARP 出口及全部关联分流规则？[y/N]: " yn || continue
               if [[ "$yn" =~ ^[Yy]$ ]]; then
                   delete_warp
                   pause
                   return 0
               fi ;;
            0) return 0 ;;
            *) menu_invalid ;;
        esac
    done
}

manage_named_split_outbound() {
    local kind="$1" prefix="$2" type="$3" add="$4" rows tag name choice yn candidate i
    local -a tags=()
    rows=$(jq -r --arg prefix "$prefix" --arg type "$type" '
      .outbounds[]? | select(.type == $type and ($type != "socks" or .version == "5") and
        (.tag // "" | . == $prefix or startswith($prefix + "-"))) |
      [.tag, (.server // ""), (.server_port // "")] | @tsv' "$CONFIG_FILE") || return 1
    printf '\n  %s 出口管理\n  1. 添加新出口\n' "$kind"
    while IFS=$'\t' read -r tag name i; do
        [ -n "$tag" ] || continue
        tags+=("$tag")
        printf '  %s. %s (%s:%s)\n' "$((${#tags[@]}+1))" "$tag" "$name" "$i"
    done <<< "$rows"
    read -rp '  选择新增或管理已有出口（回车取消）: ' choice || return 0
    [ -n "$choice" ] || return 0
    if [[ "$choice" == 1 ]]; then
        read -rp '  出口名称（如 hk、tw-home；字母、数字、下划线或连字符）: ' name || return 0
        [ -n "$name" ] || return 0
        [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,31}$ ]] || { printf '  出口名称无效。\n' >&2; return 1; }
        tag="$prefix-$name"
        if jq -e --arg tag "$tag" 'any((.outbounds[]?, .endpoints[]?); .tag == $tag)' "$CONFIG_FILE" >/dev/null; then
            printf '  出口 %s 已存在，请从列表选择更新。\n' "$tag" >&2; return 1
        fi
        "$add" "$tag"
        return
    fi
    if ! [[ "$choice" =~ ^[0-9]{1,9}$ ]] || (( 10#$choice < 2 || 10#$choice > ${#tags[@]}+1 )); then menu_invalid; return 1; fi
    tag=${tags[$((10#$choice-2))]}
    printf '  1. 更新 %s（保留关联规则）\n  2. 删除 %s 及其分流规则\n  3. 测试出口 IP\n' "$tag" "$tag"
    read -rp '  请选择 [1-3，回车取消]: ' choice || return 0
    case "$choice" in
        1) "$add" "$tag" ;;
        2) if jq -e --arg tag "$tag" '.route.final == $tag or ((.route.final // "") == "" and .outbounds[0].tag == $tag) or any(.outbounds[]?; .detour == $tag or ((.outbounds // []) | index($tag) != null))' "$CONFIG_FILE" >/dev/null; then
               printf '  此出口是默认出口或被其他出口引用，请先解除引用。\n' >&2; return 1
           fi
           read -rp "  确认删除 $tag 及其分流规则？[y/N]: " yn || return 0
           [[ "$yn" =~ ^[Yy]$ ]] || return 0
           candidate=$(config_without_split_outbound "$tag") || return 1
           apply_config_and_restart "$candidate" || return 1
           printf '  已删除出口 %s 及其分流规则。\n' "$tag" ;;
        3) local result
           result=$(probe_split_outbound "$tag" "$tag") || return 1
           printf '%s\n' "${result:-  未能取得出口 IP。}" ;;
        '') return 0 ;;
        *) menu_invalid; return 1 ;;
    esac
}

manage_socks5_outbound() {
    manage_named_split_outbound SOCKS5 socks5 socks add_socks5_outbound
    pause
}

manage_ss_outbound() {
    manage_named_split_outbound SS isp-ss shadowsocks add_ss_outbound
    pause
}

menu_warp() {
    local c exit_ip_cache='' exit_ip_config='' current_config
    while true; do
        local warp_has warp_status ai_state media_state rule_count socks_status ss_status warp_brief
        warp_has=$(has_warp_endpoint)
        warp_status=$(warp_summary_short)
        socks_status=$(jq -r '[.outbounds[]? | select(.type=="socks" and .version=="5" and (.tag // "" | test("^socks5(-[A-Za-z0-9_-]+)?$")))] | length | if .==0 then "未配置" else "\(.) 个" end' "$CONFIG_FILE")
        current_config=$(sha256sum "$CONFIG_FILE")
        if [ "$current_config" != "$exit_ip_config" ]; then
            exit_ip_cache=$(view_split_exit_ips)
            exit_ip_config=$current_config
        fi
        ss_status=$(jq -r '[.outbounds[]? | select(.type=="shadowsocks" and (.tag // "" | test("^isp-ss(-[A-Za-z0-9_-]+)?$")))] | length | if .==0 then "未配置" else "\(.) 个" end' "$CONFIG_FILE")
        local header_status="WARP $warp_status / SOCKS5 $socks_status / SS $ss_status"
        [ -z "$exit_ip_cache" ] || header_status+=$'\n'"$exit_ip_cache"
        menu_header "出口与分流" "" "$header_status"
        menu_section "分流规则（再次选择当前出口可关闭）"
        ai_state=$(split_ruleset_outbound "$WARP_AI_RULE_TAG")
        media_state=$(split_ruleset_outbound "$WARP_MEDIA_RULE_TAG")
        ai_state=${ai_state^^}; ai_state=${ai_state:-关}
        media_state=${media_state^^}; media_state=${media_state:-关}
        rule_count=$(count_split_rules)
        menu_option 1 "AI 分流 [${ai_state}]"
        menu_option 2 "流媒体分流 [${media_state}]"
        menu_option 3 "自定义域名分流"
        menu_option 4 "节点全部流量分流"
        menu_option 5 "查看 / 删除规则（${rule_count:-0} 条）"
        menu_option 9 "节点专属规则（AI / 流媒体 / 域名）"
        menu_section "出口管理"
        if [ "$warp_has" -gt 0 ]; then
            warp_brief=$(warp_stack_mode_label "$(get_warp_stack_mode)")
            menu_option 6 "WARP 管理 [${warp_brief}]"
        else
            menu_option 6 "添加 WARP 出口（免费自动注册）"
        fi
        menu_option 7 "SOCKS5 出口 [${socks_status}]"
        menu_option 8 "SS 家宽出口 [${ss_status}]（支持 ss:// 链接）"
        menu_back
        read_menu_choice "请选择 [0-9]" || return 0
        c="$REPLY"
        case "$c" in
            "") continue ;;
            1) add_warp_ai; pause ;;
            2) add_warp_media; pause ;;
            3) add_warp_route; pause ;;
            4) add_warp_node_route; pause ;;
            5) manage_warp_rules ;;
            6) menu_warp_manage ;;
            7) manage_socks5_outbound ;;
            8) manage_ss_outbound ;;
            9) add_scoped_split_rule; pause ;;
            0) return ;;
            *) menu_invalid ;;
        esac
    done
}

# ==================== 入口 ====================
if [ "${1:-}" = --ssh-bark-worker ]; then
    ssh_bark_worker follow
    exit $?
fi
# 只有交互面板会修改代理配置；只读告警进程不应争用面板锁。
acquire_lock
install_dependencies || exit 1
ensure_config || exit 1
ensure_service_def_fresh
while true; do
    show_menu
done
