#!/bin/bash
# =============================================================
#  catSafety · 防火墙 / 安全工具（统一入口）
#
#  设计目标（按优先级）:
#    1) SSH 永远不会被自己的规则封死；即使被第三方规则封了, guard 也会自动救回来
#    2) 接管第三方防火墙脚本（ufw / nftables.sh / iptables / fail2ban 混装）
#    3) 与三个内核共用一套端口账本: xray / mihomo / sing-box（+ share）
#    4) 规则可归属、可对账、可回滚、可离线自检
#
#  原则:
#    · 任何"改策略/启防火墙"的动作，前面一定先放行 SSH，并且带 deadman 自动回滚
#    · 只关自己账本里、且 owner 匹配的端口；SSH / 80 / 443 / 分享端口永不动
#    · 规则一律带 catSafety-<owner> 标记（后端支持就带）
#    · 不把别人的规则抄成自己的：接管时明确标 legacy，并允许一键回滚
#
#  CLI:
#    catSafety menu | status | takeover [--dry-run] [--yes] | sync [--prune]
#    catSafety guard | ssh {status|protect|unlock} | backend {ufw|nft|iptables|status}
#    catSafety open <owner> <port[/proto]> | close <owner> <port[/proto]> | list | check
#    catSafety f2b {install|status|unban <ip>|unban-all|whitelist <ip>}
#    catSafety backup | restore <dir> | panic | install-guard | uninstall
# =============================================================

set -u

CS_VERSION="2.0.0"
CS_ROOT="${CS_ROOT:-/etc/catSafety}"
CS_LEDGER="${CS_LEDGER:-$CS_ROOT/ledger.tsv}"
CS_STATE="${CS_STATE:-$CS_ROOT/backend}"
CS_RUN_DIR="${CS_RUN_DIR:-/run/catSafety}"

# ufw status 很贵：实测 0.15s / 97% CPU；guard 每个账本端口都调一次，
# 几十个端口就是 30-45 秒、CPU 打满。同一轮 guard 内规则不会变，缓存 2 秒。
_CS_UFW_CACHE_FILE="$CS_RUN_DIR/ufw.status"
_cs_ufw_status_cached() {
    local f="$_CS_UFW_CACHE_FILE" now mt=0
    now=$(date +%s 2>/dev/null || echo 0)
    [[ -f "$f" ]] && mt=$(stat -c %Y "$f" 2>/dev/null || echo 0)
    # 2 秒缓存：同一轮 guard 几十个端口只跑一次 ufw status。
    # 不能用普通 shell 变量缓存 —— cs_rule_exists 在 $(...) / 管道子 shell 里
    # 被调用，变量赋值回不到父进程（实测缓存在子 shell 里等于没有）。
    if [[ ! -s "$f" || $((now - mt)) -ge 2 ]]; then
        mkdir -p "${f%/*}" 2>/dev/null || true
        if ufw status 2>/dev/null >"$f.$$"; then
            mv -f "$f.$$" "$f" 2>/dev/null || rm -f "$f.$$"
        else
            rm -f "$f.$$"
        fi
    fi
    cat "$f" 2>/dev/null || true
}
_cs_ufw_cache_clear() { rm -f "$_CS_UFW_CACHE_FILE" 2>/dev/null || true; }
CS_LOG="${CS_LOG:-/var/log/catSafety.log}"
CS_BACKUP="${CS_BACKUP:-$CS_ROOT/backup}"
CS_INSTALL_DIR="${CS_INSTALL_DIR:-/opt/catSafety}"
CS_UNIT_DIR="${CS_UNIT_DIR:-/etc/systemd/system}"
CS_NFT_TABLE="${CS_NFT_TABLE:-catSafety}"

# 可选配置覆盖（root 600）: AUTO_GRACE=900 / AUTOSCAN=0/1
CS_CONFIG_FILE="${CS_CONFIG_FILE:-$CS_ROOT/config}"
if [[ -r "$CS_CONFIG_FILE" ]]; then
    # shellcheck disable=SC1090
    . "$CS_CONFIG_FILE" 2>/dev/null || true
fi
CS_AUTO_GRACE="${CS_AUTO_GRACE:-900}"
CS_AUTO_CLOSE="${CS_AUTO_CLOSE:-1}"
CS_AUTOCLOSE_FILE="${CS_AUTOCLOSE_FILE:-$CS_ROOT/autoclose}"
CS_AUTOSCAN_ALLOW_FILE="${CS_AUTOSCAN_ALLOW_FILE:-$CS_ROOT/autoscan.allow}"
CS_TOKEN_DIR="${CS_TOKEN_DIR:-$CS_ROOT/tokens}"
CS_LOCK_FILE="${CS_LOCK_FILE:-$CS_ROOT/.lock}"
CS_LOCK_TIMEOUT="${CS_LOCK_TIMEOUT:-5}"
CS_DOCKER_CACHE="${CS_DOCKER_CACHE:-$CS_ROOT/docker.tsv}"
CS_AUTOSCAN_REPORT_FILE="${CS_AUTOSCAN_REPORT_FILE:-$CS_ROOT/autoscan-report.tsv}"

# 永不自动关闭的端口（SSH 端口会被动态加进来）
CS_NEVER_TOUCH="80 443 8443"

# 颜色
if [[ -t 1 ]]; then
    R=$'\033[0m'; B=$'\033[1m'; RED=$'\033[31m'; GRN=$'\033[32m'
    YEL=$'\033[33m'; BLU=$'\033[36m'; MAG=$'\033[35m'; DIM=$'\033[2m'; CYN=$'\033[36m'
else
    R=""; B=""; RED=""; GRN=""; YEL=""; BLU=""; MAG=""; DIM=""; CYN=""
fi

# ---------------------------- 视觉（渐变 / 加载条 / 猫咪横幅） ----------------------------
cs_gradient() { # <文本>
    local text="$1" i out="" colors=(45 51 87 123 159)
    for ((i=0; i<${#text}; i++)); do
        out+="\033[38;5;${colors[i % ${#colors[@]}]}m${text:i:1}"
    done
    printf '%b\033[0m' "$out"
}

cs_loading() {
    [[ -t 1 ]] || return 0
    local bar="" i
    for i in $(seq 1 20); do
        bar+="█"
        printf '\r%b 加载中 [%-20s]%b' "$GRN" "$bar" "$R"
        sleep 0.015
    done
    printf '\r\033[K'
}

cs_banner() {
    printf '\n'
    printf '%b        |\\__/,|   (\\\n' "$GRN"
    printf '%b      _.|o o  |_   ) )%b\n' "$GRN" "$R"
    printf '%b  ---(((---(((-------------------%b\n' "$GRN" "$R"
    printf '      %b   %bv%s%b\n' "$(cs_gradient 'catSafety · 防火墙 / 安全工具')" "$DIM" "$CS_VERSION" "$R"
    printf '\n'
}

# ---------------------------- 排版工具（中文/emoji 宽度对齐） ----------------------------
export LC_ALL="${LC_ALL:-C.UTF-8}" 2>/dev/null || true

cs_w() { # 显示宽度（去掉 ANSI，中文/全角按 2）
    python3 -c '
import re, sys, unicodedata
s = re.sub(r"\x1b\[[0-9;]*m", "", sys.argv[1])
w = 0
for ch in s:
    if unicodedata.combining(ch):
        continue
    w += 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1
print(w)
' "$1"
}

cs_trunc() { # <字符串> <最大宽度>
    python3 - "$1" "${2:-60}" <<'PY'
import re, sys, unicodedata
s = re.sub(r"\x1b\[[0-9;]*m", "", sys.argv[1])
maxw = int(sys.argv[2])
w = 0; out = []
for ch in s:
    if unicodedata.combining(ch):
        out.append(ch); continue
    cw = 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1
    if w + cw > maxw - 1:          # 给省略号留 1 列
        out.append("…"); break
    w += cw; out.append(ch)
print("".join(out), end="")
PY
}

cs_pad() { # <字符串> <目标宽度>
    local s="$1" target="${2:-0}" w n
    w=$(cs_w "$s"); n=$((target - w)); (( n < 0 )) && n=0
    printf '%s%*s' "$s" "$n" ''
}

CS_W="${CS_W:-0}"
if (( CS_W <= 0 )); then
    _cols=$(tput cols 2>/dev/null || echo 80)
    [[ "$_cols" =~ ^[0-9]+$ ]] || _cols=80
    CS_W=$((_cols - 2))
    (( CS_W > 64 )) && CS_W=64
    (( CS_W < 46 )) && CS_W=46
fi

cs_box_top() { # <标题>
    local title="${1:-}" tw rest l r
    tw=$(cs_w "$title"); rest=$(( CS_W - tw - 2 )); (( rest < 0 )) && rest=0
    printf -v l '%*s' $((rest/2)) '';  l=${l// /─}
    printf -v r '%*s' $((rest - rest/2)) ''; r=${r// /─}
    printf '%b╭%s %s %s╮%b\n' "$CYN" "$l" "$title" "$r" "$R"
}
cs_box_sep() {
    local d; printf -v d '%*s' "$CS_W" ''; d=${d// /─}
    printf '%b├%s┤%b\n' "$CYN" "$d" "$R"
}
cs_box_bot() {
    local d; printf -v d '%*s' "$CS_W" ''; d=${d// /─}
    printf '%b╰%s╯%b\n' "$CYN" "$d" "$R"
}
cs_box_row() { # <可见内容>
    # ★ 不能无条件 cs_trunc：cs_trunc 会剥掉 ANSI，状态颜色就全白了。
    #   短行（绝大多数）保留原始转义；只有真的超宽才降级为无颜色截断。
    local raw="${1:-}" s n w
    w=$(cs_w " $raw")
    if (( w <= CS_W - 1 )); then
        s=" $raw"
    else
        s=" $(cs_trunc "$raw" $((CS_W-1)))"
    fi
    n=$(( CS_W - $(cs_w "$s") )); (( n < 0 )) && n=0
    printf '%b│%b%s%*s%b│%b\n' "$CYN" "$R" "$s" "$n" '' "$CYN" "$R"
}
cs_box_kv() { # <标签> <值> [颜色]
    local label="$1" value="$2" color="${3:-}" l
    l=$(cs_pad "$label" 12)
    cs_box_row "$(printf '%b%s%b  %s' "${B}${color}" "$l" "$R" "$value")"
}
cs_box_menu() { # <编号> <名称> <说明> [颜色]
    local num="$1" name="$2" desc="$3" color="${4:-$GRN}" left
    left=$(cs_pad "$num  $name" 16)
    cs_box_row "$(printf '%b%s%b %s' "$color" "$left" "$R" "$desc")"
}
cs_rule() {
    local d; printf -v d '%*s' "$CS_W" ''; d=${d// /─}
    printf '%b%s%b\n' "$CYN" "$d" "$R"
}

# ---------------------------- 基础工具 ----------------------------
cs_root_check() {
    [[ ${EUID:-$(id -u)} -eq 0 ]] || { echo -e "${RED}需要 root 运行${R}" >&2; exit 1; }
}
cs_log() {
    mkdir -p "$CS_ROOT" 2>/dev/null
    printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$CS_LOG" 2>/dev/null || true
}
ok()   { printf '  %b[OK]%b %s\n' "$GRN" "$R" "$*"; }
warn() { printf '  %b[WARN]%b %s\n' "$YEL" "$R" "$*"; }
err()  { printf '  %b[ERR]%b %s\n' "$RED" "$R" "$*" >&2; }
info() { printf '  %b[--]%b %s\n' "$DIM" "$R" "$*"; }
die()  { err "$*"; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }
hr()   { cs_rule 2>/dev/null || printf '%s\n' "──────────────────────────────────────────────────────────────"; }
pause_() {
    printf '\n  按回车继续...'; read -r _ || true
}
confirm_() { # <提示> [默认 y/N]
    local p="$1" d="${2:-n}" a
    printf '  %s ' "$p"
    read -r a || return 1
    a="${a:-$d}"
    [[ "$a" == [yY]* ]]
}

# ---------------------------- 端口/协议/地址族解析 ----------------------------
cs_port_num_ok() { [[ "${1:-}" =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
cs_proto_ok() { case "${1:-}" in tcp|udp|both) return 0 ;; *) return 1 ;; esac; }
cs_family_ok() { case "${1:-}" in v4|v6|both) return 0 ;; *) return 1 ;; esac; }
cs_owner_name_ok() { [[ "${1:-}" =~ ^[A-Za-z0-9._-]{1,40}$ ]]; }
cs_owner_reserved() { case "${1:-}" in ssh|web) return 0 ;; *) return 1 ;; esac; }

cs_parse_range() { # <port|start-end|start:end> → "start end" (成功返回 0)
    local s="${1:-}" a b
    if [[ "$s" =~ ^([0-9]+)[-:]([0-9]+)$ ]]; then
        a="${BASH_REMATCH[1]}"; b="${BASH_REMATCH[2]}"
    elif [[ "$s" =~ ^([0-9]+)$ ]]; then
        a="$s"; b="$s"
    else
        return 1
    fi
    cs_port_num_ok "$a" || return 1
    cs_port_num_ok "$b" || return 1
    (( 10#$a <= 10#$b )) || return 1
    printf '%s %s\n' "$((10#$a))" "$((10#$b))"
}

# <port|start-end[/proto]|proto:port|port[/proto]> → "start proto range"
# range 为空表示单端口；非空时形如 "10000-20000"（start 与 range 第一段相同）。
cs_parse_port_spec() {
    local s="${1:-}"
    local proto="" rest="$s" sub="" rng
    case "$rest" in
        tcp:*|udp:*|both:*) proto="${rest%%:*}"; rest="${rest#*:}" ;;
    esac
    if [[ "$rest" == */* ]]; then
        sub="${rest##*/}"; rest="${rest%%/*}"
        if [[ -z "$proto" ]]; then proto="$sub"
        elif [[ "$proto" != "$sub" ]]; then return 1
        fi
    fi
    [[ -n "$proto" ]] || proto="both"
    cs_proto_ok "$proto" || return 1
    local start end
    read -r start end < <(cs_parse_range "$rest") || return 1
    if (( start == end )); then rng=""; else rng="${start}-${end}"; fi
    printf '%s %s %s\n' "$start" "$proto" "$rng"
}

# 兼容旧入口：输出 "port proto"（旧单端口调用）；范围输出 "start-end proto"。
cs_norm_port() {
    local start proto rng
    read -r start proto rng < <(cs_parse_port_spec "${1:-}") || return 1
    if [[ -n "$rng" ]]; then printf '%s %s' "$rng" "$proto"; else printf '%s %s' "$start" "$proto"; fi
}

cs_family_list() { # <v4|v6|both> → 每行一个族
    case "${1:-both}" in
        v4) echo v4 ;;
        v6) echo v6 ;;
        both) printf 'v4\nv6\n' ;;
        *) return 1 ;;
    esac
}

cs_range_dport() { # <port> <range> <sep>  → iptables/ufw 用 ':'，nft 用 '-'
    local port="$1" range="$2" sep="${3:-:}"
    if [[ -n "$range" ]]; then
        printf '%s' "${range/-/$sep}"
    else
        printf '%s' "$port"
    fi
}

cs_port_in_range() { # <port> <range|empty>
    local p="$1" range="$2" a b
    if [[ -z "$range" ]]; then [[ "$p" == "$1" ]]; return; fi
    [[ "$range" =~ ^([0-9]+)-([0-9]+)$ ]] || return 1
    a="${BASH_REMATCH[1]}"; b="${BASH_REMATCH[2]}"
    (( 10#$p >= 10#$a && 10#$p <= 10#$b ))
}

# ---------------------------- 账本 ----------------------------
# v2 行: owner proto port tag created_at family lease range
# v1 行只有前 5 列；读取时 family 缺省为 both、lease 缺省为 0、range 缺省为空。
cs_ledger_init() {
    mkdir -p "$CS_ROOT" 2>/dev/null
    [[ -f "$CS_LEDGER" ]] || : >"$CS_LEDGER"
    chmod 600 "$CS_LEDGER" 2>/dev/null || true
}

cs_ledger_add() { # <owner> <proto> <port> [tag] [family] [lease] [range]
    local owner="${1:?}" proto="${2:?}" port="${3:?}" tag="${4:-}" family="${5:-both}" lease="${6:-0}" range="${7:-}" ts
    cs_ledger_init
    cs_port_num_ok "$port" || return 1
    cs_proto_ok "$proto" || return 1
    cs_family_ok "$family" || return 1
    [[ -z "$lease" ]] && lease=0
    [[ "$lease" =~ ^[0-9]+$ ]] || return 1
    if [[ -n "$range" ]]; then
        local a b
        [[ "$range" =~ ^([0-9]+)-([0-9]+)$ ]] || return 1
        a="${BASH_REMATCH[1]}"; b="${BASH_REMATCH[2]}"
        [[ "$a" == "$port" ]] || return 1
        cs_port_num_ok "$a" && cs_port_num_ok "$b" || return 1
        (( 10#$a <= 10#$b )) || return 1
        range="$((10#$a))-$((10#$b))"
    fi
    if cs_ledger_has_exact "$owner" "$proto" "$port" "$family" "$range"; then
        return 0
    fi
    ts=$(date +%s)
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$owner" "$proto" "$port" "${tag//$'\t'/ }" "$ts" "$family" "$lease" "$range" >>"$CS_LEDGER"
}

cs_ledger_del() { # <owner> <proto> <port> [range] [family]
    local owner="${1:?}" proto="${2:?}" port="${3:?}" range="${4:-}" family="${5:-}" tmp
    [[ -f "$CS_LEDGER" ]] || return 0
    tmp=$(mktemp) || return 1
    awk -F'\t' -v o="$owner" -v p="$proto" -v n="$port" -v r="$range" -v f="$family" '
        {
            fam=($6==""?"both":$6); rg=$8
            match_owner=($1==o && $2==p && $3==n)
            if (match_owner && (r=="" || rg==r) && (f=="" || fam==f)) next
            print
        }' "$CS_LEDGER" >"$tmp" && mv -f "$tmp" "$CS_LEDGER"
}

cs_ledger_del_exact() { # <owner> <proto> <port> <family> <range>
    local owner="${1:?}" proto="${2:?}" port="${3:?}" family="${4:-both}" range="${5:-}" tmp
    [[ -f "$CS_LEDGER" ]] || return 0
    tmp=$(mktemp) || return 1
    awk -F'\t' -v o="$owner" -v p="$proto" -v n="$port" -v f="$family" -v r="$range" '
        {
            fam=($6==""?"both":$6); rg=$8
            if ($1==o && $2==p && $3==n && fam==f && rg==r) next
            print
        }' "$CS_LEDGER" >"$tmp" && mv -f "$tmp" "$CS_LEDGER"
}

cs_ledger_has() { # <owner> <proto> <port> [family] [range]
    [[ -f "$CS_LEDGER" ]] || return 1
    awk -F'\t' -v o="$1" -v p="$2" -v n="$3" -v f="${4:-}" -v r="${5:-}" '
        {
            fam=($6==""?"both":$6); rg=$8
            if ($1==o && $2==p && $3==n && (f=="" || fam==f) && (r=="" || rg==r)) { found=1; exit }
        }
        END { exit(found?0:1) }' "$CS_LEDGER" 2>/dev/null
}

cs_ledger_has_exact() { # <owner> <proto> <port> <family> <range>
    [[ -f "$CS_LEDGER" ]] || return 1
    awk -F'\t' -v o="$1" -v p="$2" -v n="$3" -v f="${4:-both}" -v r="${5:-}" '
        {
            fam=($6==""?"both":$6); rg=$8
            if ($1==o && $2==p && $3==n && fam==f && rg==r) { found=1; exit }
        }
        END { exit(found?0:1) }' "$CS_LEDGER" 2>/dev/null
}

cs_ledger_has_proto_port() { # <tcp|udp|both> <port> 任意 owner
    [[ -f "$CS_LEDGER" ]] || return 1
    awk -F'\t' -v p="$1" -v n="$2" '
        ($2==p || $2=="both") && $3==n { found=1; exit }
        END { exit(found?0:1) }' "$CS_LEDGER" 2>/dev/null
}

cs_ledger_ports() { # 所有端口(去重)
    [[ -f "$CS_LEDGER" ]] || return 0
    cut -f3 "$CS_LEDGER" | grep -E '^[0-9]+$' | sort -nu
}

cs_ledger_rows() { [[ -f "$CS_LEDGER" ]] && cat "$CS_LEDGER"; }

cs_rule_ok_for() { # <proto> <port> [family] [range]：both 必须 tcp 与 udp 都覆盖
    local proto="$1" port="$2" family="${3:-both}" range="${4:-}"
    case "$proto" in
        tcp|udp) cs_rule_exists "$proto" "$port" "$family" "$range" ;;
        both|"") cs_rule_exists tcp "$port" "$family" "$range" \
                 && cs_rule_exists udp "$port" "$family" "$range" ;;
        *) return 1 ;;
    esac
}

cs_ledger_has_port() { # <port> → 任意 owner 是否登记
    [[ -f "$CS_LEDGER" ]] || return 1
    awk -F'\t' -v n="$1" '$3==n { found=1; exit } END { exit(found?0:1) }' "$CS_LEDGER" 2>/dev/null
}

cs_ledger_owner_of() { # <port> → owner(s)
    [[ -f "$CS_LEDGER" ]] || return 0
    awk -F'\t' -v n="$1" '$3==n {print $1}' "$CS_LEDGER" | sort -u | paste -sd, -
}

# ---------------------------- SSH 检测 ----------------------------
cs_ssh_ports() {
    # guard 启动时会把结果导出到 CS_SSH_PORTS_CACHE；子 shell 也能直接读。
    if [[ -n "${CS_SSH_PORTS_CACHE:-}" ]]; then
        printf '%s\n' "$CS_SSH_PORTS_CACHE"
        return 0
    fi
    # 同一轮 guard 会为每个账本端口调 cs_is_ssh_port → cs_ssh_ports；
    # 每次都跑 ss + sshd -T + grep 配置文件，几十个端口就是十几秒。
    # 2 秒文件缓存（同样不能用 shell 变量：调用发生在 $(...) 子 shell 里）。
    local _f="$CS_RUN_DIR/ssh-ports" _now _mt=0
    _now=$(date +%s 2>/dev/null || echo 0)
    [[ -f "$_f" ]] && _mt=$(stat -c %Y "$_f" 2>/dev/null || echo 0)
    if [[ -s "$_f" && $((_now - _mt)) -lt 2 ]]; then
        cat "$_f"; return 0
    fi
    local out=""
    # 1) 正在监听的 sshd（最真实）
    if have ss; then
        out+=$'\n'$(ss -Hltnp 2>/dev/null | grep -i sshd \
            | sed -n 's/.*[[:space:]]\{1,\}[^ ]*:\([0-9]\{1,5\}\)[[:space:]].*/\1/p')
    fi
    # 2) sshd -T（会把 Include 也算进去）
    if have sshd; then
        out+=$'\n'$(sshd -T 2>/dev/null | awk '$1=="port"{print $2}')
    fi
    # 3) 配置文件
    local f
    for f in /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf; do
        [[ -r "$f" ]] || continue
        out+=$'\n'$(grep -hiE '^[[:space:]]*Port[[:space:]]+' "$f" 2>/dev/null | awk '{print $2}')
    done
    # 4) 兜底：只有完全探测不到时才假设 22（否则会误报）
    local got
    got=$(printf '%s\n' "$out" | tr -d '\r' | grep -E '^[0-9]+$' | sort -nu)
    [[ -z "$got" ]] && got=22
    mkdir -p "${_f%/*}" 2>/dev/null || true
    if printf '%s\n' "$got" >"$_f.$$" 2>/dev/null; then
        mv -f "$_f.$$" "$_f" 2>/dev/null || rm -f "$_f.$$"
    fi
    printf '%s\n' "$got"
}

cs_ssh_listening() { # 返回 0=至少一个 SSH 端口在监听
    local p
    while read -r p; do
        [[ -n "$p" ]] || continue
        local addrs a
        addrs=$(ss -Hltn 2>/dev/null | awk '{print $4}')
        while IFS= read -r a; do
            [[ "$a" == *":${p}" ]] && return 0
        done <<<"$addrs"
    done < <(cs_ssh_ports)
    return 1
}

cs_is_ssh_port() {
    local p="$1" s
    if [[ -n "${CS_SSH_PORTS_CACHE:-}" ]]; then
        for s in $CS_SSH_PORTS_CACHE; do [[ "$s" == "$p" ]] && return 0; done
        return 1
    fi
    for s in $(cs_ssh_ports); do [[ "$s" == "$p" ]] && return 0; done
    return 1
}
cs_is_protected() { # <port>
    local p="$1" w
    cs_is_ssh_port "$p" && return 0
    for w in $CS_NEVER_TOUCH; do [[ "$w" == "$p" ]] && return 0; done
    return 1
}

# ---------------------------- 后端探测/选择 ----------------------------
cs_backend_get() {
    if [[ -n "${CS_BACKEND_CACHE:-}" ]]; then
        printf '%s' "$CS_BACKEND_CACHE"; return 0
    fi
    [[ -s "$CS_STATE" ]] && { tr -d '[:space:]' <"$CS_STATE"; return 0; }
    # 自动探测：先看谁在管，再看有什么
    if have ufw && ufw status 2>/dev/null | grep -q '^Status: active'; then echo ufw; return 0; fi
    if have nft && nft list table inet "$CS_NFT_TABLE" >/dev/null 2>&1; then echo nft; return 0; fi
    if have firewall-cmd && firewall-cmd --state 2>/dev/null | grep -q running; then echo firewalld; return 0; fi
    if have ufw; then echo ufw; return 0; fi
    if have nft; then echo nft; return 0; fi
    if have iptables; then echo iptables; return 0; fi
    echo none
}

cs_backend_set() {
    case "${1:-}" in ufw|nft|firewalld|iptables) ;; *) return 1 ;; esac
    mkdir -p "$CS_ROOT" 2>/dev/null
    printf '%s\n' "$1" >"$CS_STATE"
    cs_log "backend -> $1"
}

cs_backend_active() {
    case "$(cs_backend_get)" in
        ufw)        have ufw && _cs_ufw_status_cached | grep -q '^Status: active' ;;
        nft)        have nft && nft list table inet "$CS_NFT_TABLE" >/dev/null 2>&1 ;;
        firewalld)  have firewall-cmd && firewall-cmd --state 2>/dev/null | grep -q running ;;
        iptables)   have iptables && iptables -S INPUT 2>/dev/null | grep -q -- '--dport' ;;
        *) return 1 ;;
    esac
}

# ---------------------------- 外部防火墙探测 ----------------------------
cs_foreign_list() {
    local out=""
    if have ufw && ufw status 2>/dev/null | grep -q '^Status: active'; then out+="ufw(active) "; fi
    if systemctl is-active --quiet nftables 2>/dev/null; then out+="nftables.service "; fi
    if systemctl is-active --quiet nftables-ufw-panel 2>/dev/null; then out+="nftables-ufw-panel.service "; fi
    if systemctl is-active --quiet sb-panel-nft 2>/dev/null; then out+="sb-panel-nft.service "; fi
    if have firewall-cmd && firewall-cmd --state 2>/dev/null | grep -q running; then out+="firewalld "; fi
    if have fail2ban-client && fail2ban-client status 2>/dev/null | grep -q 'Jail list'; then out+="fail2ban "; fi
    if crontab -l 2>/dev/null | grep -qE '@reboot .*iptables-restore'; then out+="cron:iptables-restore "; fi
    if [[ -f /etc/iptables/rules.v4 ]]; then out+="iptables-persistent "; fi
    printf '%s' "$out"
}

# ---------------------------- 后端：能力与规则是否存在 ----------------------------
CS_UFW_DEFAULT_FILE="${CS_UFW_DEFAULT_FILE:-/etc/default/ufw}"
cs_ufw_ipv6_enabled() {
    have ufw || return 1
    if [[ -r "$CS_UFW_DEFAULT_FILE" ]]; then
        grep -qiE '^[[:space:]]*IPV6[[:space:]]*=[[:space:]]*"?yes"?' "$CS_UFW_DEFAULT_FILE"
        return $?
    fi
    return 0
}

# 后端是否能真实覆盖指定地址族（不能覆盖必须如实返回非 0）。
cs_backend_supports_family() { # <v4|v6|both>
    local fam="${1:-both}" be f
    be="${CS_BACKEND_CACHE:-$(cs_backend_get)}"
    cs_family_ok "$fam" || return 1
    for f in $(cs_family_list "$fam"); do
        case "$be" in
            ufw)
                have ufw || return 2
                if [[ "$f" == "v6" ]] && ! cs_ufw_ipv6_enabled; then return 2; fi ;;
            nft)
                have nft || return 2 ;;
            iptables)
                if [[ "$f" == "v4" ]]; then have iptables || return 2
                else have ip6tables || return 2; fi ;;
            firewalld)
                have firewall-cmd || return 2 ;;
            *) return 2 ;;
        esac
    done
    return 0
}

cs_ufw_rule_exists() { # <proto> <port-or-range> <family>
    local proto="$1" spec="${2//-/:}" family="${3:-both}"
    local target="${spec}/${proto}" dump line
    local v4=0 v6=0 standard=0 added=0 active=0
    if ufw status 2>/dev/null | grep -q '^Status: active'; then
        active=1; dump=$(_cs_ufw_status_cached)
    else
        dump=$(ufw show added 2>/dev/null)
    fi
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        [[ "$line" == *"$target"* ]] || continue
        case "$line" in
            ufw\ allow*|ufw\ limit*)
                added=1
                if [[ "$line" == *"from ::/0"* || "$line" == *"from ::1"* ]]; then v6=1
                elif [[ "$line" == *"from 0.0.0.0/0"* ]]; then v4=1
                else standard=1; fi ;;
            *)
                (( active )) || continue
                [[ "$line" == *"ALLOW"* || "$line" == *"LIMIT"* ]] || continue
                if [[ "$line" == *"(v6)"* || "$line" == *"::/0"* ]]; then v6=1
                elif [[ "$line" == *"0.0.0.0/0"* ]]; then v4=1
                else v4=1; fi ;;
        esac
    done <<<"$dump"
    if (( standard )); then
        if (( added )); then
            v4=1
            cs_ufw_ipv6_enabled && v6=1
        else
            # 运行态标准规则会分别出现 v4 与 v6 行；只有单行说明该族不可用。
            :
        fi
    fi
    case "$family" in
        v4) (( v4 )) ;;
        v6) (( v6 )) ;;
        both) (( v4 && v6 )) ;;
        *) return 1 ;;
    esac
}

# 覆盖任意 owner（用户手工/其他 owner）的放行规则都算覆盖。
# 返回：0=请求的地址族都已覆盖；1=缺失；2=后端缺该地址族能力。
cs_rule_exists() { # <proto: tcp|udp> <port> [family] [range]
    local proto="$1" port="$2" family="${3:-both}" range="${4:-}"
    local spec="${range:-$port}"
    local be f out line
    be="${CS_BACKEND_CACHE:-$(cs_backend_get)}"
    cs_proto_ok "$proto" && [[ "$proto" != "both" ]] || return 1
    cs_family_ok "$family" || return 1
    case "$be" in
        ufw)
            have ufw || return 2
            if [[ "$family" == "both" || "$family" == "v6" ]] && ! cs_ufw_ipv6_enabled; then
                return 2
            fi
            for f in $(cs_family_list "$family"); do
                cs_ufw_rule_exists "$proto" "$spec" "$f" || return 1
            done
            return 0 ;;
        nft)
            have nft || return 2
            # 不用 `nft | grep -q`: grep 提前退出会让 nft 收到 SIGPIPE，
            # 加上 pipefail 时整条管道被判失败 —— 实测同样的规则查询会
            # 间歇性返回"不存在"（20 次里错 8 次，guard 会被误导）。
            out=$(nft -a list chain inet "$CS_NFT_TABLE" input 2>/dev/null)
            [[ -n "$out" ]] || return 1
            local v4=0 v6=0 any=0
            while IFS= read -r line; do
                [[ "$line" == *"${proto} dport ${spec} accept"* ]] || continue
                case "$line" in
                    *"meta nfproto ipv4"*) v4=1 ;;
                    *"meta nfproto ipv6"*) v6=1 ;;
                    *"meta nfproto"*) ;;
                    *) any=1 ;;
                esac
            done <<<"$out"
            case "$family" in
                v4) (( any || v4 )) ;;
                v6) (( any || v6 )) ;;
                both) (( (any || v4) && (any || v6) )) ;;
                *) return 1 ;;
            esac
            return $? ;;
        iptables)
            local dportspec; dportspec=$(cs_range_dport "$port" "$range" ":")
            for f in $(cs_family_list "$family"); do
                local bin
                if [[ "$f" == "v4" ]]; then bin=iptables; else bin=ip6tables; fi
                have "$bin" || return 2
                if ! "$bin" -S INPUT 2>/dev/null \
                    | grep -E -- "-p ${proto}([[:space:]]|$)" \
                    | grep -F -- "--dport ${dportspec} " \
                    | grep -F -- "-j ACCEPT" >/dev/null; then
                    return 1
                fi
            done
            return 0 ;;
        firewalld)
            have firewall-cmd || return 2
            if [[ "$family" == "v6" ]]; then
                firewall-cmd --query-port="${spec}/${proto}" 2>/dev/null || return 1
            else
                firewall-cmd --query-port="${spec}/${proto}" 2>/dev/null || return 1
            fi
            return 0 ;;
        *) return 2 ;;
    esac
}

# ---------------------------- 并发锁（flock；不可用时 mkdir 回退） ----------------------------
CS_LOCK_HELD=0
CS_LOCK_FALLBACK=0
cs_lock() {
    (( CS_LOCK_HELD )) && return 0
    mkdir -p "$CS_ROOT" 2>/dev/null || true
    if have flock; then
        exec 9>"$CS_LOCK_FILE" || return 1
        if [[ "${CS_LOCK_TIMEOUT}" == "0" ]]; then
            flock -n 9 || { exec 9>&-; return 1; }
        else
            flock -w "${CS_LOCK_TIMEOUT}" 9 || { exec 9>&-; return 1; }
        fi
        CS_LOCK_HELD=1
        return 0
    fi
    local d="${CS_LOCK_FILE}.d"
    if mkdir "$d" 2>/dev/null; then CS_LOCK_HELD=1; CS_LOCK_FALLBACK=1; return 0; fi
    return 1
}
cs_unlock() {
    (( CS_LOCK_HELD )) || return 0
    if (( CS_LOCK_FALLBACK )); then rmdir "${CS_LOCK_FILE}.d" 2>/dev/null || true
    else exec 9>&-; fi
    CS_LOCK_HELD=0; CS_LOCK_FALLBACK=0
    return 0
}

cs_range_hits_protected() { # <start-end> 或 <port>
    local s="${1:-}" a b w
    if [[ "$s" =~ ^([0-9]+)-([0-9]+)$ ]]; then a="${BASH_REMATCH[1]}"; b="${BASH_REMATCH[2]}"
    elif [[ "$s" =~ ^([0-9]+)$ ]]; then a="$s"; b="$s"
    else return 0; fi
    for w in $(cs_ssh_ports) $CS_NEVER_TOUCH; do
        [[ "$w" =~ ^[0-9]+$ ]] || continue
        (( 10#$w >= 10#$a && 10#$w <= 10#$b )) && return 0
    done
    return 1
}

# 其它账本行是否仍需要同一条规则（用于共享端口的精确回收）
cs_ledger_other_needs_rule() { # <proto> <port> <family> <range>
    local proto="$1" port="$2" family="${3:-both}" range="${4:-}"
    [[ -f "$CS_LEDGER" ]] || return 1
    awk -F'\t' -v p="$proto" -v n="$port" -v f="$family" -v r="$range" '
        {
            rp=$2; rf=($6==""?"both":$6); rr=$8
            if (rp!="both" && rp!=p) next
            if ($3!=n || rr!=r) next
            if (rf==f || rf=="both" || f=="both") { found=1; exit }
        }
        END { exit(found?0:1) }' "$CS_LEDGER" 2>/dev/null
}

# ---------------------------- 放行/关闭（后端分发） ----------------------------
# 统一入口：校验 -> 锁 -> 记账 -> 改规则；失败回滚账本与本事务新增的规则。
cs_open() { # <owner> <proto> <port> [tag] [family] [lease] [range]
    local owner="${1:-}" proto="${2:-}" port="${3:-}" tag="${4:-}" family="${5:-both}" lease="${6:-0}" range="${7:-}"
    cs_owner_name_ok "$owner" || { err "owner 名非法（允许字母数字._-，最多 40 字符）: $owner"; return 1; }
    cs_owner_reserved "$owner" && { err "owner 名保留: $owner"; return 1; }
    cs_proto_ok "$proto" || { err "协议非法: $proto"; return 1; }
    cs_port_num_ok "$port" || { err "端口非法: $port"; return 1; }
    cs_family_ok "$family" || { err "family 只能是 v4|v6|both: $family"; return 1; }
    [[ -z "$lease" ]] && lease=0
    [[ "$lease" =~ ^[0-9]+$ ]] || { err "lease 秒数非法: $lease"; return 1; }
    if [[ -n "$range" ]]; then
        local a b
        [[ "$range" =~ ^([0-9]+)-([0-9]+)$ ]] || { err "range 非法: $range"; return 1; }
        a="${BASH_REMATCH[1]}"; b="${BASH_REMATCH[2]}"
        [[ "$a" == "$port" ]] || { err "范围 $range 必须从 port $port 开始"; return 1; }
        cs_port_num_ok "$a" && cs_port_num_ok "$b" || { err "range 非法: $range"; return 1; }
        (( 10#$a <= 10#$b )) || { err "range 非法: $range"; return 1; }
    fi
    cs_range_hits_protected "${range:-$port}" && { warn "端口/范围 ${range:-$port} 包含受保护端口（SSH/系统），拒绝开放"; return 1; }
    cs_lock || { err "操作锁被占用（$CS_LOCK_FILE），稍后重试"; return 1; }
    local existed=0
    if cs_ledger_has_exact "$owner" "$proto" "$port" "$family" "$range"; then existed=1; fi
    if ! cs_backend_supports_family "$family"; then
        err "后端 $(cs_backend_get) 无法覆盖地址族 $family"
        cs_unlock; return 2
    fi
    mkdir -p "$CS_ROOT" 2>/dev/null || true
    local before="$CS_ROOT/.ledger.txn.$$"
    cp -f "$CS_LEDGER" "$before" 2>/dev/null || : >"$before"
    if (( ! existed )); then
        cs_ledger_add "$owner" "$proto" "$port" "$tag" "$family" "$lease" "$range" || {
            rm -f "$before"; cs_unlock; return 1; }
    fi
    if ! cs_backend_open "$owner" "$proto" "$port" "$family" "$range"; then
        cp -f "$before" "$CS_LEDGER" 2>/dev/null || true
        if (( ! existed )); then cs_backend_close "$owner" "$proto" "$port" "$family" "$range" >/dev/null 2>&1 || true; fi
        rm -f "$before"; cs_unlock
        err "后端放行失败，已回滚账本"
        return 1
    fi
    rm -f "$before"; cs_unlock
    cs_log "open $owner $proto/$port range=${range:-none} family=$family tag=$tag"
    return 0
}

cs_backend_open() { # <owner> <proto> <port> [family] [range]
    local owner="$1" proto="$2" port="$3" family="${4:-both}" range="${5:-}" p
    cs_backend_supports_family "$family" >/dev/null 2>&1 || return 2
    for p in tcp udp; do
        [[ "$proto" == "both" || "$proto" == "$p" ]] || continue
        case "$(cs_backend_get)" in
            ufw)
                cs_ufw_allow "$owner" "$p" "$port" "$family" "$range" || return $? ;;
            nft)
                # 未启用时只记账；否则 open 一个端口会顺手建出 policy drop 表
                if [[ "$(cs_enabled_get)" == "1" ]]; then cs_nft_rebuild || return 1; fi ;;
            iptables)
                cs_ipt_allow "$owner" "$p" "$port" "$family" "$range" || return $? ;;
            firewalld)
                firewall-cmd --zone=public --add-port="$(cs_range_dport "$port" "$range" ":")/${p}" --permanent >/dev/null 2>&1 || return 1
                firewall-cmd --reload >/dev/null 2>&1 || true ;;
            *) return 1 ;;
        esac
    done
    return 0
}

cs_close() { # <owner> <proto> <port> [family] [range]
    local owner="${1:-}" proto="${2:-}" port="${3:-}" family="${4:-}" range="${5:-}"
    cs_is_protected "$port" && { warn "端口 $port 受保护（SSH/系统端口），拒绝关闭"; return 1; }
    [[ -n "$proto" ]] || proto=both
    cs_proto_ok "$proto" || { err "协议非法: $proto"; return 1; }
    [[ -z "$family" ]] || cs_family_ok "$family" || { err "family 非法: $family"; return 1; }
    [[ -z "$range" ]] || { [[ "$range" =~ ^([0-9]+)-([0-9]+)$ ]] || { err "range 非法: $range"; return 1; }; }
    cs_lock || { err "操作锁被占用（$CS_LOCK_FILE），稍后重试"; return 1; }
    [[ -f "$CS_LEDGER" ]] || { warn "账本为空，拒绝关闭"; cs_unlock; return 1; }
    local req_protos req_fams
    case "$proto" in
        both) req_protos="tcp udp" ;;
        tcp|udp) req_protos="$proto" ;;
    esac
    case "${family:-both}" in
        both) req_fams="v4 v6" ;;
        v4|v6) req_fams="$family" ;;
    esac
    local matched=0 removed="" raw r_owner r_proto r_port r_tag r_ts r_family r_lease r_range
    local row_protos row_fams removed_protos remaining_protos removed_fams remaining_fams rp rf
    local tmp="$CS_ROOT/.ledger.close.$$"
    mkdir -p "$CS_ROOT" 2>/dev/null || true
    local before="$CS_ROOT/.ledger.txn.$$"
    cp -f "$CS_LEDGER" "$before" 2>/dev/null || : >"$before"
    : >"$tmp" || { rm -f "$before"; cs_unlock; return 1; }
    while IFS= read -r raw; do
        [[ -n "$raw" ]] || continue
        IFS=$'\t' read -r r_owner r_proto r_port r_tag r_ts r_family r_lease r_range <<<"$raw"
        r_family="${r_family:-both}"; r_range="${r_range:-}"
        if [[ -n "$range" && "$r_range" != "$range" ]]; then
            printf '%s\n' "$raw" >>"$tmp"; continue
        fi
        if [[ "$r_owner" != "$owner" || "$r_port" != "$port" ]]; then
            printf '%s\n' "$raw" >>"$tmp"; continue
        fi
        case "$r_proto" in
            both|"") row_protos="tcp udp" ;;
            tcp|udp) row_protos="$r_proto" ;;
            *) row_protos="tcp udp" ;;
        esac
        case "$r_family" in
            both) row_fams="v4 v6" ;;
            v4|v6) row_fams="$r_family" ;;
            *) row_fams="v4 v6" ;;
        esac
        removed_protos=""; remaining_protos=""
        for rp in $row_protos; do
            case " $req_protos " in
                *" $rp "*) removed_protos+="$rp " ;;
                *) remaining_protos+="$rp " ;;
            esac
        done
        removed_fams=""; remaining_fams=""
        for rf in $row_fams; do
            case " $req_fams " in
                *" $rf "*) removed_fams+="$rf " ;;
                *) remaining_fams+="$rf " ;;
            esac
        done
        if [[ -z "${removed_protos// /}" || -z "${removed_fams// /}" ]]; then
            printf '%s\n' "$raw" >>"$tmp"; continue
        fi
        matched=1
        for rp in $removed_protos; do
            for rf in $removed_fams; do removed+="$rp|$rf|$r_range"$'\n'; done
        done
        # 保留未被关闭的 (proto,family) 单元；部分关闭时拆成精确单元，避免丢掉交集外组合。
        for rp in $row_protos; do
            for rf in $row_fams; do
                if [[ " $removed_protos " == *" $rp "* && " $removed_fams " == *" $rf "* ]]; then
                    continue
                fi
                printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
                    "$r_owner" "$rp" "$r_port" "$r_tag" "$r_ts" "$rf" "$r_lease" "$r_range" >>"$tmp"
            done
        done
    done <"$CS_LEDGER"
    if (( ! matched )); then
        rm -f "$tmp" "$before"; cs_unlock
        warn "账本里没有 $owner $proto/$port${family:+ family=$family} —— 不归本工具管，拒绝关闭"
        return 1
    fi
    mv -f "$tmp" "$CS_LEDGER" || { rm -f "$tmp" "$before"; cs_unlock; return 1; }
    local removed_unique; removed_unique=$(printf '%s' "$removed" | sort -u)
    local failed=0
    while IFS='|' read -r rp rf r_range; do
        [[ -n "$rp" ]] || continue
        if ! cs_backend_close "$owner" "$rp" "$port" "$rf" "$r_range"; then failed=1; break; fi
    done <<<"$removed_unique"
    if (( failed )); then
        cp -f "$before" "$CS_LEDGER" 2>/dev/null || true
        while IFS='|' read -r rp rf r_range; do
            [[ -n "$rp" ]] || continue
            cs_backend_open "$owner" "$rp" "$port" "$rf" "$r_range" >/dev/null 2>&1 || true
        done <<<"$removed_unique"
        rm -f "$before"; cs_unlock
        err "后端关闭失败，已回滚账本并重放规则"
        return 1
    fi
    rm -f "$before"
    # 只有该端口已无任何账本归属时，才清扫第三方内核残留规则（绝不动其它 catSafety owner）。
    if ! cs_ledger_has_port "$port"; then cs_purge_kernel_rules "$port"; fi
    cs_unlock
    cs_log "close $owner $proto/$port family=${family:-any} range=${range:-any}"
    return 0
}

cs_backend_close() { # <owner> <proto> <port> [family] [range]
    local owner="$1" proto="$2" port="$3" family="${4:-both}" range="${5:-}" p
    for p in tcp udp; do
        [[ "$proto" == "both" || "$proto" == "$p" ]] || continue
        case "$(cs_backend_get)" in
            ufw)
                # 共享端口：还有别的账本行需要这条规则就保留，避免误删他人规则。
                if cs_ledger_other_needs_rule "$p" "$port" "$family" "$range"; then continue; fi
                cs_ufw_close "$owner" "$p" "$port" "$family" "$range" || return 1 ;;
            nft)
                cs_nft_rebuild || return 1 ;;
            iptables)
                cs_ipt_del "$owner" "$p" "$port" "$family" "$range" || return 1 ;;
            firewalld)
                if cs_ledger_other_needs_rule "$p" "$port" "$family" "$range"; then continue; fi
                firewall-cmd --zone=public --remove-port="$(cs_range_dport "$port" "$range" ":")/${p}" --permanent >/dev/null 2>&1 || true
                firewall-cmd --reload >/dev/null 2>&1 || true ;;
            *) return 1 ;;
        esac
    done
    return 0
}

# ---------------------------- 后端：nftables（自有表，policy drop） ----------------------------
# 设计: 用独立的 inet catSafety 表，hook priority -10（最先执行），policy drop。
# 好处: 规则归属清晰，不受别的表/脚本影响；接管后本工具就是唯一入口。
# 注意: 建表必须在**同一个事务**里把 SSH 放行规则一起写进去，否则中间会断 SSH。
cs_web_rules() { # 输出 "proto port"：Web 保护协议感知（TCP 80/443/8443；仅监听时 UDP/443）
    local p
    for p in 80 443 8443; do
        if ss -Hltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${p}$"; then
            echo "tcp $p"
        fi
    done
    if ss -Huln 2>/dev/null | awk '{print $4}' | grep -qE '[:.]443$'; then
        echo "udp 443"
    fi
}

cs_nft_ruleset() { # 生成完整规则文本（stdout）
    local s ssh_ports owner proto port tag ts family lease range pr pt fpref
    ssh_ports=$(cs_ssh_ports | paste -sd' ' -)
    cat <<EOF
flush chain inet ${CS_NFT_TABLE} input
add rule inet ${CS_NFT_TABLE} input ct state established,related accept
add rule inet ${CS_NFT_TABLE} input iif lo accept
add rule inet ${CS_NFT_TABLE} input icmp type echo-request accept
add rule inet ${CS_NFT_TABLE} input icmpv6 type { echo-request, nd-neighbor-solicit, nd-neighbor-advert, nd-router-advert } accept
add rule inet ${CS_NFT_TABLE} input udp dport 68 accept comment "catSafety-dhcp"
add rule inet ${CS_NFT_TABLE} input udp dport 546 accept comment "catSafety-dhcpv6"
EOF
    for s in $ssh_ports; do
        echo "add rule inet ${CS_NFT_TABLE} input tcp dport ${s} accept comment \"catSafety-ssh\""
    done
    # 系统 Web 端口：只放行实际在监听的入口；UDP/443 单独识别（QUIC），不误挡 HTTP/3。
    while read -r pr pt; do
        [[ -n "$pr" && -n "$pt" ]] || continue
        echo "add rule inet ${CS_NFT_TABLE} input ${pr} dport ${pt} accept comment \"catSafety-web\""
    done < <(cs_web_rules)
    # 账本里的端口：逐行按 proto/family/range 生成，绝不把 TCP 端口顺手开成 UDP。
    if [[ -f "$CS_LEDGER" ]]; then
        while IFS=$'\t' read -r owner proto port tag ts family lease range; do
            [[ "$port" =~ ^[0-9]+$ ]] || continue
            [[ "$owner" == "ssh" || "$owner" == "web" ]] && continue
            family="${family:-both}"; range="${range:-}"; pt="${range:-$port}"
            fpref=""
            case "$family" in
                v4) fpref="meta nfproto ipv4 " ;;
                v6) fpref="meta nfproto ipv6 " ;;
            esac
            for pr in tcp udp; do
                [[ "$proto" == "both" || "$proto" == "$pr" ]] || continue
                echo "add rule inet ${CS_NFT_TABLE} input ${fpref}${pr} dport ${pt} accept comment \"catSafety-${owner}\""
            done
        done <"$CS_LEDGER"
    fi
}

cs_nft_create() { # 首次建表：一个事务里建链 + SSH 放行 + 账本端口
    local body
    body=$(cs_nft_ruleset | sed 's/^flush chain inet .* input$//')
    nft -f - <<EOF
table inet ${CS_NFT_TABLE} {
  chain input {
    type filter hook input priority -10; policy drop;
$(printf '%s\n' "$body" | sed 's/^add rule inet '"${CS_NFT_TABLE}"' input //; s/^/    /')
  }
}
EOF
}

cs_nft_rebuild() { # 已有表：原子 flush + 重建
    have nft || return 1
    mkdir -p "$CS_ROOT" 2>/dev/null
    local f; f=$(mktemp) || return 1
    if ! nft list table inet "$CS_NFT_TABLE" >/dev/null 2>&1; then
        cs_nft_ruleset | sed '1d' >"$f"     # 去掉 flush 行
        if nft -f - <<EOF
table inet ${CS_NFT_TABLE} {
  chain input {
    type filter hook input priority -10; policy drop;
$(sed 's/^add rule inet '"${CS_NFT_TABLE}"' input //; s/^/    /' "$f")
  }
}
EOF
        then rm -f "$f"; return 0; else rm -f "$f"; return 1; fi
    fi
    # 一个事务加载；失败时旧表保持不动，绝不退化成分步执行（避免半写）。
    cs_nft_ruleset >"$f"
    if nft -f "$f" 2>/dev/null; then rm -f "$f"; return 0; fi
    rm -f "$f"
    return 1
}

cs_nft_delete() {
    have nft || return 0
    nft delete table inet "$CS_NFT_TABLE" 2>/dev/null || true
}

# ---------------------------- 后端：iptables ----------------------------
cs_ipt_cmt() { printf '%s' "catSafety-$1"; }

cs_ipt_allow() { # <owner> <proto> <port> [family] [range]
    local owner="$1" proto="$2" port="$3" family="${4:-both}" range="${5:-}"
    local c; c=$(cs_ipt_cmt "$owner")
    local dport f bin
    dport=$(cs_range_dport "$port" "$range" ":")
    for f in $(cs_family_list "$family"); do
        if [[ "$f" == "v4" ]]; then bin=iptables; else bin=ip6tables; fi
        have "$bin" || return 2
        if ! "$bin" -C INPUT -p "$proto" --dport "$dport" -m comment --comment "$c" -j ACCEPT 2>/dev/null; then
            "$bin" -I INPUT 1 -p "$proto" --dport "$dport" -m comment --comment "$c" -j ACCEPT 2>/dev/null || return 1
        fi
    done
    return 0
}

cs_ipt_del() { # <owner> <proto> <port> [family] [range]
    local owner="$1" proto="$2" port="$3" family="${4:-both}" range="${5:-}"
    local c line f bin dport
    c=$(cs_ipt_cmt "$owner")
    dport=$(cs_range_dport "$port" "$range" ":")
    for f in $(cs_family_list "$family"); do
        if [[ "$f" == "v4" ]]; then bin=iptables; else bin=ip6tables; fi
        have "$bin" || continue
        while :; do
            # 注意: iptables -S 输出的 comment 不带引号；只删本 owner 的规则
            line=$("$bin" -S INPUT 2>/dev/null \
                | grep -E -- "-p ${proto}([[:space:]]|$)" \
                | grep -F -- "--dport ${dport} " \
                | grep -F -- "--comment ${c}" | head -1)
            [[ -n "$line" ]] || break
            line="${line/-A INPUT /-D INPUT }"
            "$bin" $line 2>/dev/null || return 1
        done
    done
    return 0
}

cs_ipt_base_rules() { # 基础放行：established / lo / icmp / SSH / web；v4+v6 成对
    local proto p rc=0 pr pt
    have iptables || return 1
    iptables -C INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null \
        || iptables -I INPUT 1 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || rc=1
    iptables -C INPUT -i lo -j ACCEPT 2>/dev/null || iptables -I INPUT 1 -i lo -j ACCEPT 2>/dev/null || rc=1
    iptables -C INPUT -p icmp -j ACCEPT 2>/dev/null || iptables -I INPUT 1 -p icmp -j ACCEPT 2>/dev/null || rc=1
    iptables -C INPUT -p udp --dport 68 -j ACCEPT 2>/dev/null || iptables -I INPUT 1 -p udp --dport 68 -j ACCEPT 2>/dev/null || rc=1
    if have ip6tables; then
        ip6tables -C INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null \
            || ip6tables -I INPUT 1 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || rc=1
        ip6tables -C INPUT -i lo -j ACCEPT 2>/dev/null || ip6tables -I INPUT 1 -i lo -j ACCEPT 2>/dev/null || rc=1
        ip6tables -C INPUT -p ipv6-icmp -j ACCEPT 2>/dev/null || ip6tables -I INPUT 1 -p ipv6-icmp -j ACCEPT 2>/dev/null || rc=1
        ip6tables -C INPUT -p udp --dport 546 -j ACCEPT 2>/dev/null || ip6tables -I INPUT 1 -p udp --dport 546 -j ACCEPT 2>/dev/null || rc=1
    else
        rc=1
    fi
    for p in $(cs_ssh_ports); do
        cs_ipt_allow ssh tcp "$p" both || rc=1
    done
    while read -r pr pt; do
        [[ -n "$pr" && -n "$pt" ]] || continue
        cs_ipt_allow web "$pr" "$pt" both || rc=1
    done < <(cs_web_rules)
    return $rc
}

cs_ipt_policy() { # drop|accept
    local act="${1:-drop}"
    have iptables || return 1
    if [[ "$act" == "drop" ]]; then
        # 先确认基础放行和 SSH 双栈都写入成功，再切换到 DROP；半写状态不切策略。
        cs_ipt_base_rules || return 1
        iptables -P INPUT DROP 2>/dev/null || return 1
        have ip6tables || return 1
        ip6tables -P INPUT DROP 2>/dev/null || return 1
    else
        iptables -P INPUT ACCEPT 2>/dev/null || true
        have ip6tables && ip6tables -P INPUT ACCEPT 2>/dev/null || true
    fi
    return 0
}

# ---------------------------- 后端：ufw ----------------------------
cs_ufw_allow() { # <owner> <proto> <port> [family] [range]
    local owner="$1" proto="$2" port="$3" family="${4:-both}" range="${5:-}" spec
    have ufw || return 1
    cs_proto_ok "$proto" && [[ "$proto" != "both" ]] || return 1
    cs_family_ok "$family" || return 1
    if [[ "$family" == "both" || "$family" == "v6" ]] && ! cs_ufw_ipv6_enabled; then
        return 2
    fi
    spec=$(cs_range_dport "$port" "$range" ":")
    case "$family" in
        both)
            ufw allow "${spec}/${proto}" comment "catSafety-${owner}" >/dev/null 2>&1 || return 1 ;;
        v4)
            ufw allow from 0.0.0.0/0 to any port "${spec}" proto "${proto}" comment "catSafety-${owner}" >/dev/null 2>&1 || return 1 ;;
        v6)
            ufw allow from ::/0 to any port "${spec}" proto "${proto}" comment "catSafety-${owner}" >/dev/null 2>&1 || return 1 ;;
    esac
    _cs_ufw_cache_clear
    return 0
}

cs_ufw_close() { # <owner> <proto> <port> [family] [range]：按 comment/编号精确删除，绝不按端口裸删
    local owner="$1" proto="$2" port="$3" family="${4:-both}" range="${5:-}" target spec
    have ufw || return 1
    spec=$(cs_range_dport "$port" "$range" ":")
    target="${spec}/${proto}"
    local active=0
    ufw status 2>/dev/null | grep -q '^Status: active' && active=1
    if (( active )); then
        local nums n
        nums=$(ufw status numbered 2>/dev/null | awk -v t="$target" -v f="$family" '
            index($0,"catSafety-") && index($0,t) {
                v6 = (index($0,"(v6)") || index($0,"::/0"))
                if (f=="v4" && v6) next
                if (f=="v6" && !v6) next
                line=$0
                sub(/^\[[ ]*/,"",line)
                sub(/\].*/,"",line)
                if (line ~ /^[0-9]+$/) print line
            }' | sort -rn)
        [ -n "$nums" ] || return 0
        for n in $nums; do
            ufw --force delete "$n" >/dev/null 2>&1 || return 1
        done
        _cs_ufw_cache_clear
        return 0
    fi
    # ufw 未启用时 status 为空；按带 comment 的规则语法删除（仍不按裸端口删）。
    case "$family" in
        both) ufw --force delete allow "${spec}/${proto}" comment "catSafety-${owner}" >/dev/null 2>&1 || return 1 ;;
        v4)   ufw --force delete allow from 0.0.0.0/0 to any port "${spec}" proto "${proto}" comment "catSafety-${owner}" >/dev/null 2>&1 || return 1 ;;
        v6)   ufw --force delete allow from ::/0 to any port "${spec}" proto "${proto}" comment "catSafety-${owner}" >/dev/null 2>&1 || return 1 ;;
    esac
    _cs_ufw_cache_clear
    return 0
}

cs_ufw_ensure() { # 只放行，不启停；按 family/range 精确生成，失败不静默
    local p proto pr pt owner port tag ts family lease range rc=0
    have ufw || return 1
    for p in $(cs_ssh_ports); do
        cs_ufw_allow ssh tcp "$p" both || rc=1
    done
    while read -r pr pt; do
        [[ -n "$pr" && -n "$pt" ]] || continue
        cs_ufw_allow web "$pr" "$pt" both || rc=1
    done < <(cs_web_rules)
    if [[ -f "$CS_LEDGER" ]]; then
        while IFS=$'\t' read -r owner proto port tag ts family lease range; do
            [[ "$port" =~ ^[0-9]+$ ]] || continue
            [[ "$owner" == "ssh" || "$owner" == "web" ]] && continue
            family="${family:-both}"; range="${range:-}"
            for p in tcp udp; do
                [[ "$proto" == "both" || "$proto" == "$p" ]] || continue
                cs_ufw_allow "$owner" "$p" "$port" "$family" "$range" || rc=1
            done
        done <"$CS_LEDGER"
    fi
    return $rc
}

cs_ufw_status() { have ufw && ufw status 2>/dev/null; }

# ---------------------------- 启用状态 / deadman ----------------------------
cs_enabled_get() { [[ -s "$CS_ROOT/enabled" ]] && cat "$CS_ROOT/enabled" || echo 0; }
cs_enabled_set() { mkdir -p "$CS_ROOT"; printf '%s\n' "$1" >"$CS_ROOT/enabled"; }

CS_DEADMAN_PID=""
cs_deadman_start() { # <回滚命令> [秒=180]
    local cmd="$1" secs="${2:-180}" pidf="$CS_ROOT/.deadman.pid"
    mkdir -p "$CS_ROOT"
    nohup sh -c "sleep ${secs}; ${cmd}; echo deadman-fired \$(date +%F_%T) >>'${CS_LOG}'" \
        >/dev/null 2>&1 &
    CS_DEADMAN_PID=$!
    printf '%s\n' "$CS_DEADMAN_PID" >"$pidf" 2>/dev/null
    cs_log "deadman armed: ${secs}s → ${cmd} (pid $CS_DEADMAN_PID)"
}
cs_deadman_cancel() {
    local pidf="$CS_ROOT/.deadman.pid" pid
    [[ -f "$pidf" ]] || return 0
    pid=$(cat "$pidf" 2>/dev/null)
    [[ -n "$pid" ]] && kill "$pid" 2>/dev/null
    rm -f "$pidf"
    cs_log "deadman cancelled"
}

# ---------------------------- SSH 保护 ----------------------------
cs_ssh_rule_missing() { # 输出缺失的 SSH 端口
    local p miss=""
    while read -r p; do
        [[ -n "$p" ]] || continue
        cs_rule_exists tcp "$p" || miss+=" $p"
    done < <(cs_ssh_ports)
    printf '%s' "$miss"
}

cs_ssh_protect() { # 确保每个 SSH 端口都有放行规则
    local p n=0
    case "$(cs_backend_get)" in
        ufw)
            while read -r p; do cs_ufw_allow ssh tcp "$p" both >/dev/null 2>&1 && n=$((n+1)); done < <(cs_ssh_ports) ;;
        nft)
            # 表不存在 = 防火墙还没启用：不要为了"放行 SSH"顺手建出 policy drop 表
            if nft list table inet "$CS_NFT_TABLE" >/dev/null 2>&1; then
                cs_nft_rebuild >/dev/null 2>&1 && n=1
            else
                info "nft 防火墙未启用，跳过 SSH 规则重建（启用时会自动带上）"
            fi ;;
        iptables)
            while read -r p; do cs_ipt_allow ssh tcp "$p" && n=$((n+1)); done < <(cs_ssh_ports) ;;
        firewalld)
            while read -r p; do firewall-cmd --zone=public --add-port="${p}/tcp" --permanent >/dev/null 2>&1 && n=$((n+1)); done < <(cs_ssh_ports)
            firewall-cmd --reload >/dev/null 2>&1 || true ;;
    esac
    (( n > 0 )) && ok "SSH 放行已确保（$(cs_ssh_ports | paste -sd, -)）"
    return 0
}

cs_ssh_verify() { # 0=所有 SSH 端口都有规则
    local miss; miss=$(cs_ssh_rule_missing)
    [[ -z "${miss// /}" ]]
}

cs_ssh_status() {
    local p
    cs_box_top "SSH 保护"
    cs_box_kv "SSH 端口" "$(cs_ssh_ports | paste -sd' ' -)"
    cs_box_kv "监听" "$(cs_ssh_listening && echo "${GRN}运行中${R}" || echo "${RED}未监听${R}")"
    cs_box_kv "后端" "$(cs_backend_get)"
    cs_box_sep
    while read -r p; do
        [[ -n "$p" ]] || continue
        if cs_rule_exists tcp "$p"; then
            cs_box_row "$(printf '  %-8s %b已放行%b' "${p}/tcp" "$GRN" "$R")"
        else
            cs_box_row "$(printf '  %-8s %b未放行 ← 危险%b' "${p}/tcp" "$RED" "$R")"
        fi
    done < <(cs_ssh_ports)
    # 第三方 DROP
    if have iptables; then
        while read -r p; do
            if iptables -S INPUT 2>/dev/null | grep -E -- "--dport ${p} .* -j (DROP|REJECT)" >/dev/null; then
                cs_box_row "$(printf '  %b发现第三方 DROP/REJECT 针对 %s%b' "$YEL" "$p" "$R")"
            fi
        done < <(cs_ssh_ports)
    fi
    cs_box_bot
}

# ---------------------------- 启用 / 停用 ----------------------------
cs_apply() { # 按 enabled 状态重建当前后端（不做启停决策）
    local be; be=$(cs_backend_get)
    case "$be" in
        nft)      cs_nft_rebuild ;;
        ufw)
            cs_ufw_ensure || return 1
            if [[ "$(cs_enabled_get)" == "1" ]]; then
                ufw --force enable >/dev/null 2>&1 || return 1
                _cs_ufw_cache_clear
            fi ;;
        iptables)
            cs_ipt_base_rules || return 1
            if [[ -f "$CS_LEDGER" ]]; then
                local owner proto port tag ts family lease range p proto2
                while IFS=$'\t' read -r owner proto port tag ts family lease range; do
                    [[ "$port" =~ ^[0-9]+$ ]] || continue
                    [[ "$owner" == "ssh" || "$owner" == "web" ]] && continue
                    family="${family:-both}"; range="${range:-}"
                    for p in tcp udp; do
                        [[ "$proto" == "both" || "$proto" == "$p" ]] || continue
                        cs_ipt_allow "$owner" "$p" "$port" "$family" "$range" || return 1
                    done
                done <"$CS_LEDGER"
            fi
            if [[ "$(cs_enabled_get)" == "1" ]]; then cs_ipt_policy drop || return 1
            else cs_ipt_policy accept || return 1; fi ;;
        firewalld) : ;;
        *) return 1 ;;
    esac
}

cs_enable() { # 启用防火墙（带 deadman + SSH 校验）
    local be; be=$(cs_backend_get)
    cs_ssh_listening || { err "sshd 没在监听，拒绝启用防火墙（防止把自己关在外面）"; return 1; }
    # ufw 未启用时 status 看不到规则，不能据此判断"缺失"（会误报）
    if [[ "$be" != "ufw" ]] || ufw status 2>/dev/null | grep -q '^Status: active'; then
        local miss; miss=$(cs_ssh_rule_missing)
        if [[ -n "${miss// /}" ]]; then
            warn "SSH 端口规则缺失:$miss —— 先补齐"
            cs_ssh_protect >/dev/null 2>&1
        fi
    fi

    case "$be" in
        ufw)
            have ufw || { err "未安装 ufw"; return 1; }
            if ! cs_ufw_ipv6_enabled; then
                warn "UFW 未启用 IPv6（$CS_UFW_DEFAULT_FILE 中 IPV6!=yes）；本次不会假称覆盖 IPv6"
            fi
            cs_ufw_ensure || { err "ufw 规则写入失败（或后端无法覆盖请求的地址族）"; return 1; }
            # ufw 未启用时 status 不显示规则，必须用 show added 校验
            local missu="" up
            for up in $(cs_ssh_ports); do
                ufw show added 2>/dev/null | grep -qE "allow ${up}/tcp" || missu+=" $up"
            done
            [[ -z "${missu// /}" ]] || { err "SSH 放行规则未进入 ufw 队列:$missu"; return 1; }
            cs_deadman_start "ufw disable >/dev/null 2>&1; echo 'DEADMAN: ufw disabled'" 180
            ufw default deny incoming >/dev/null 2>&1
            ufw default allow outgoing >/dev/null 2>&1
            ufw --force enable >/dev/null 2>&1 || { cs_deadman_cancel; err "ufw 启用失败"; return 1; }
            _cs_ufw_cache_clear
            sleep 1
            if ! cs_ssh_verify; then
                err "启用后 SSH 规则缺失，立即回滚"
                ufw disable >/dev/null 2>&1
                _cs_ufw_cache_clear
                cs_deadman_cancel
                return 1
            fi
            cs_deadman_cancel
            ;;
        nft)
            have nft || { err "未安装 nftables"; return 1; }
            cs_deadman_start "nft delete table inet ${CS_NFT_TABLE} >/dev/null 2>&1; echo 'DEADMAN: nft table dropped'" 180
            cs_nft_rebuild || { cs_deadman_cancel; err "nft 规则加载失败"; return 1; }
            sleep 1
            if ! cs_ssh_verify; then
                err "nft 下 SSH 规则缺失，立即回滚"
                cs_nft_delete
                cs_deadman_cancel
                return 1
            fi
            cs_deadman_cancel
            ;;
        iptables)
            have iptables || { err "未安装 iptables"; return 1; }
            cs_deadman_start "iptables -P INPUT ACCEPT >/dev/null 2>&1; ip6tables -P INPUT ACCEPT >/dev/null 2>&1; echo 'DEADMAN: iptables policy accept'" 180
            cs_ipt_base_rules || { cs_deadman_cancel; err "iptables 基础规则写入失败（v4/v6 需成对）"; return 1; }
            cs_ipt_policy drop || { cs_deadman_cancel; err "iptables 策略设置失败"; return 1; }
            sleep 1
            if ! cs_ssh_verify; then
                err "iptables 下 SSH 规则缺失，立即回滚"
                cs_ipt_policy accept
                cs_deadman_cancel
                return 1
            fi
            cs_deadman_cancel
            ;;
        *) err "未知后端"; return 1 ;;
    esac
    cs_enabled_set 1
    cs_log "firewall enabled backend=$be"
    ok "防火墙已启用（后端: $be）"
    if ! cs_ssh_verify; then
        warn "SSH 规则异常，已启用 guard 兜底；如失联请用服务商控制台执行: catSafety panic"
    fi
    cs_install_guard >/dev/null 2>&1 || true
    return 0
}

cs_disable() {
    local be; be=$(cs_backend_get)
    case "$be" in
        ufw)      have ufw && ufw disable >/dev/null 2>&1; _cs_ufw_cache_clear ;;
        nft)      cs_nft_delete ;;
        iptables) cs_ipt_policy accept ;;
        firewalld) have firewall-cmd && firewall-cmd --panic-off >/dev/null 2>&1 ;;
    esac
    cs_enabled_set 0
    cs_log "firewall disabled backend=$be"
    ok "防火墙已停用（规则保留在账本里，随时可恢复）"
}

# 紧急放行：不删规则，只把策略改回 ACCEPT / 停用后端
cs_panic() {
    cs_disable
    # 再兜一层：把常见第三方 DROP 策略也放回
    have iptables && iptables -P INPUT ACCEPT 2>/dev/null || true
    have ip6tables && ip6tables -P INPUT ACCEPT 2>/dev/null || true
    have ufw && ufw disable >/dev/null 2>&1 || true
    cs_nft_delete
    ok "PANIC 完成：所有已知防火墙策略已放行"
}

# ---------------------------- guard（SSH 自动抢救） ----------------------------
cs_guard() {
    local be enabled changed=0 p
    _cs_ufw_cache_clear
    rm -f "$CS_RUN_DIR/ssh-ports" 2>/dev/null || true
    unset CS_SSH_PORTS_CACHE CS_UFW_ALLOW_CACHE CS_UFW_ALLOW_CACHE
    be=$(cs_backend_get)
    enabled=$(cs_enabled_get)
    [[ "$enabled" == "1" ]] || return 0
    # 一次算好，导出给所有子 shell；下面几十个账本端口只做字符串比较。
    export CS_BACKEND_CACHE="$be"
    export CS_SSH_PORTS_CACHE="$(cs_ssh_ports)"
    if [[ "$be" == "ufw" ]] && have ufw; then
        export CS_UFW_ALLOW_CACHE="$(ufw status 2>/dev/null | awk '$2=="ALLOW"{print $1}' | tr '\n' ' ')"
    fi
    mkdir -p "$CS_ROOT" 2>/dev/null
    date +%s >"$CS_ROOT/guard.last" 2>/dev/null
    cs_owners_sync >/dev/null 2>&1 || true
    # guard 每分钟跑，但全量 autoscan 会遍历所有监听端口（1000+ 子进程、
    # 实测 4s/95% CPU）。SSH 抢救仍然每分钟；autoscan 默认 5 分钟一次。
    CS_AUTOSYNC_THROTTLE=1 cs_autosync >/dev/null 2>&1 || true

    # 0) 后端状态丢失（被删/被停）→ 按账本重建
    if ! cs_backend_active; then
        warn "guard: 后端 $be 未生效，按账本重建"
        cs_apply >/dev/null 2>&1 || true
        changed=1
    fi

    # 1) SSH 规则缺失 → 补
    local miss; miss=$(cs_ssh_rule_missing)
    if [[ -n "${miss// /}" ]]; then
        warn "guard: SSH 规则缺失:$miss → 自动补放行"
        cs_ssh_protect >/dev/null 2>&1 || true
        changed=1
    fi

    # 2) sshd 没在监听 → 尝试拉起（只一次）
    if ! cs_ssh_listening; then
        if [[ "$(readlink /proc/self/ns/net 2>/dev/null)" != "$(readlink /proc/1/ns/net 2>/dev/null)" ]]; then
            warn "guard: 非主机命名空间，跳过 sshd 重启"
            return 0
        fi
        warn "guard: sshd 未监听 → 尝试重启"
        systemctl restart ssh >/dev/null 2>&1 || systemctl restart sshd >/dev/null 2>&1 || true
        sleep 1
        changed=1
    fi

    # 1.5) 账本里的其它端口规则缺失 → 按账本整体重放（防火墙自愈）
    local miss_any=0 owner proto port tag ts family lease range
    if [[ -f "$CS_LEDGER" ]]; then
        while IFS=$'\t' read -r owner proto port tag ts family lease range; do
            [[ "$port" =~ ^[0-9]+$ ]] || continue
            [[ "$owner" == "ssh" || "$owner" == "web" ]] && continue
            cs_is_protected "$port" && continue
            family="${family:-both}"; range="${range:-}"
            if ! cs_rule_ok_for "$proto" "$port" "$family" "$range"; then miss_any=1; break; fi
        done <"$CS_LEDGER"
    fi
    if (( miss_any )); then
        warn "guard: 账本端口规则缺失 → 按账本重放"
        cs_apply >/dev/null 2>&1 || true
        changed=1
    fi

    # 2.5) 外来 nft 表里针对 SSH 的 drop：无法安全自动改别人的表，至少告警
    if [[ "$be" == "nft" ]] && have nft; then
        while read -r p; do
            [[ -n "$p" ]] || continue
            if nft list ruleset 2>/dev/null | grep -E "dport ${p}([^0-9]|$)" | grep -qi 'drop'; then
                warn "guard: 检测到外来 nft 规则可能 drop SSH $p（请检查其它 nft 表）"
                cs_log "guard warning: foreign nft drop for ssh $p"
            fi
        done < <(cs_ssh_ports)
    fi

    # 3) 第三方针对 SSH 的 DROP/REJECT → 在 iptables 最前面插 ACCEPT（同表可救）
    if have iptables; then
        while read -r p; do
            [[ -n "$p" ]] || continue
            if iptables -S INPUT 2>/dev/null | grep -E -- "--dport ${p} .* -j (DROP|REJECT)" >/dev/null; then
                warn "guard: 发现第三方 DROP/REJECT 针对 SSH $p，插入救急放行"
                iptables -I INPUT 1 -p tcp --dport "$p" -m comment --comment "catSafety-ssh-rescue" -j ACCEPT 2>/dev/null || true
                have ip6tables && ip6tables -I INPUT 1 -p tcp --dport "$p" -m comment --comment "catSafety-ssh-rescue" -j ACCEPT 2>/dev/null || true
                changed=1
            fi
        done < <(cs_ssh_ports)
    fi

    _cs_ufw_cache_clear
    if (( changed )); then
        cs_log "guard: repaired ssh/firewall state"
        printf 'guard repaired at %s\n' "$(date '+%F %T')" >>"$CS_ROOT/guard.log" 2>/dev/null
    fi
    return 0
}

# ---------------------------- 三内核端口发现 ----------------------------
CS_X_DIR="${CS_X_DIR:-/root/catmi/xray/conf}"
CS_M_DIR="${CS_M_DIR:-/root/catmi/mihomo/conf/config.d}"
CS_SB_DIR="${CS_SB_DIR:-/root/catmi/sing-box/config}"
CS_X_LEDGER="${CS_X_LEDGER:-/root/catmi/xray/.fw-ports}"
CS_M_LEDGER="${CS_M_LEDGER:-/root/catmi/mihomo/.fw-ports}"
CS_SB_LEDGER="${CS_SB_LEDGER:-/root/catmi/sing-box/.fw-ports}"

cs_scan_xray_entries() { # 输出 "proto port"
    [[ -d "$CS_X_DIR" ]] || return 0
    python3 - "$CS_X_DIR" <<'PY' 2>/dev/null
import glob, json, os, sys
d = sys.argv[1]
entries = set()
for f in glob.glob(os.path.join(d, "*.json")):
    try:
        j = json.load(open(f, encoding="utf-8"))
    except Exception:
        continue
    for ib in (j.get("inbounds") or []):
        p = ib.get("port")
        if not isinstance(p, int):
            continue
        listen = str(ib.get("listen") or "")
        if listen in ("127.0.0.1", "::1"):
            continue
        net = str((ib.get("streamSettings") or {}).get("network") or "")
        proto = str(ib.get("protocol") or "")
        if proto in ("wireguard", "hysteria") or net in ("kcp", "quic"):
            entries.add(("udp", p))
        else:
            entries.add(("tcp", p))
for proto, p in sorted(entries, key=lambda x: (x[1], x[0])):
    print(proto, p)
PY
}

cs_scan_mihomo_entries() {
    [[ -d "$CS_M_DIR" ]] || return 0
    python3 - "$CS_M_DIR" <<'PY' 2>/dev/null
import glob, os, re, sys
d = sys.argv[1]
udp_types = {"tuic", "hysteria", "hysteria2", "wireguard"}
entries = set()
for f in glob.glob(os.path.join(d, "*.yaml")):
    inl = False
    cur = None
    def flush(cur):
        if not cur:
            return
        p = cur.get("port")
        if not re.fullmatch(r"[0-9]+", str(p or "")):
            return
        typ = cur.get("type", "")
        entries.add(("udp" if typ in udp_types else "tcp", int(p)))
    with open(f, encoding="utf-8", errors="ignore") as fh:
        for raw in fh:
            line = raw.rstrip("\n")
            if re.match(r"^listeners:\s*$", line):
                flush(cur); cur = None; inl = True; continue
            if inl and re.match(r"^[A-Za-z]", line):
                flush(cur); cur = None; inl = False; continue
            if not inl:
                continue
            m = re.match(r"^(\s*)-\s*(.*)$", line)
            if m:
                flush(cur); cur = {}
                rest = m.group(2)
                if ":" in rest:
                    k, v = rest.split(":", 1); cur[k.strip()] = v.strip().strip('"\'')
                continue
            m = re.match(r"^\s+([A-Za-z0-9_-]+):\s*(.*)$", line)
            if m:
                if cur is None:
                    cur = {}
                cur[m.group(1)] = m.group(2).strip().strip('"\'')
    flush(cur)
for proto, p in sorted(entries, key=lambda x: (x[1], x[0])):
    print(proto, p)
PY
}

cs_scan_singbox_entries() {
    [[ -d "$CS_SB_DIR" ]] || return 0
    python3 - "$CS_SB_DIR" <<'PY' 2>/dev/null
import glob, json, os, sys
d = sys.argv[1]
entries = set()
for f in glob.glob(os.path.join(d, "*.json")):
    try:
        j = json.load(open(f, encoding="utf-8"))
    except Exception:
        continue
    for ib in (j.get("inbounds") or []):
        p = ib.get("listen_port")
        if isinstance(p, int):
            typ = str(ib.get("type") or "")
            if typ in ("hysteria", "hysteria2", "tuic", "wireguard"):
                entries.add(("udp", p))
            elif typ == "shadowsocks":
                entries.add(("both", p))
            else:
                entries.add(("tcp", p))
for proto, p in sorted(entries, key=lambda x: (x[1], x[0])):
    print(proto, p)
PY
}

cs_scan_xray() { cs_scan_xray_entries | awk '{print $2}' | sort -nu; }
cs_scan_mihomo() { cs_scan_mihomo_entries | awk '{print $2}' | sort -nu; }
cs_scan_singbox() { cs_scan_singbox_entries | awk '{print $2}' | sort -nu; }

cs_scan_ledger_file() { # <file>
    [[ -r "$1" ]] || return 0
    grep -E '^[0-9]+$' "$1" 2>/dev/null | sort -nu
}

cs_kernel_entries() { # <xray|mihomo|sing-box> → "proto port"
    # ★ 只认**当前配置里的监听端口**。三家的 .fw-ports 账本在生产上已经证明会漂移
    #   (实测 SB 218 条 / 实际 17 个)，拿它当来源会把早已删掉的端口重新打开。
    #   只有配置目录不存在（换机器/只装了账本）时才回退到账本。
    local entries led p
    case "$1" in
        xray)     entries=$(cs_scan_xray_entries);     led="$CS_X_LEDGER" ;;
        mihomo)   entries=$(cs_scan_mihomo_entries);   led="$CS_M_LEDGER" ;;
        sing-box) entries=$(cs_scan_singbox_entries);  led="$CS_SB_LEDGER" ;;
        *) return 0 ;;
    esac
    if [[ -n "$entries" ]]; then
        printf '%s\n' "$entries"
    else
        while read -r p; do [[ -n "$p" ]] && echo "both $p"; done < <(cs_scan_ledger_file "$led")
    fi
}

cs_kernel_ports() { # <xray|mihomo|sing-box>
    cs_kernel_entries "$1" | awk '{print $2}' | sort -nu
}

cs_kernel_sync() { # [--prune] [--dry-run]
    local prune=0 dry=0 a owner proto p n=0 added=0 entries have cur sp
    for a in "$@"; do
        case "$a" in
            --prune) prune=1 ;;
            --dry-run) dry=1 ;;
        esac
    done
    for owner in xray mihomo sing-box; do
        entries=$(cs_kernel_entries "$owner")
        [[ -n "$entries" ]] || { info "$owner: 未发现端口（未安装或目录不存在）"; continue; }
        info "$owner: $(printf '%s ' $entries)"
        while read -r proto p; do
            [[ -n "$proto" && -n "$p" ]] || continue
            cs_is_protected "$p" && continue
            have=0
            if [[ "$proto" == "both" ]]; then
                if cs_ledger_has "$owner" both "$p" \
                   || { cs_ledger_has "$owner" tcp "$p" && cs_ledger_has "$owner" udp "$p"; }; then
                    have=1
                fi
            else
                if cs_ledger_has "$owner" "$proto" "$p" || cs_ledger_has "$owner" both "$p"; then
                    have=1
                fi
            fi
            if (( dry )); then
                (( have )) || { echo "    + $owner $proto/$p"; added=$((added+1)); }
                continue
            fi
            if (( ! have )); then
                cs_open "$owner" "$proto" "$p" "kernel" both 0 "" >/dev/null 2>&1 && { added=$((added+1)); n=$((n+1)); }
            else
                n=$((n+1))
            fi
        done < <(printf '%s\n' "$entries")
        if (( prune )); then
            cur=" "
            while read -r _ p; do [[ -n "$p" ]] && cur+="$p "; done < <(printf '%s\n' "$entries")
            while IFS=$'\t' read -r o proto port tag ts family lease range; do
                [[ "$o" == "$owner" ]] || continue
                [[ "$cur" == *" $port "* ]] && continue
                cs_is_protected "$port" && continue
                (( dry )) && { echo "    - $owner $proto/$port"; continue; }
                cs_close "$owner" "$proto" "$port" "${family:-both}" "${range:-}" >/dev/null 2>&1 || true
            done <"$CS_LEDGER"
        fi
    done
    # 分享服务端口（如果存在）
    local sp=""
    [[ -r /run/proxy-share-service/port ]] && sp=$(tr -dc '0-9' </run/proxy-share-service/port)
    if [[ -n "$sp" ]]; then
        if (( dry )); then echo "    + share tcp/$sp"; else cs_open share tcp "$sp" "share-service" >/dev/null 2>&1 || true; fi
    fi
    (( dry )) || ok "内核端口同步完成（已处理 $n 个，新增 $added 个）"
}

# ---------------------------- 自动开放监听端口 / 账本对账 ----------------------------
# 用户需求: "找本机对外端口自动开放"，同时不能影响三内核自己开关端口。
# 做法: 以**监听状态**为准每分钟对账：
#   · 新监听的非回环端口 → 自动放行（owner=auto）
#   · 账本里有、但既不监听、也不在对应内核当前配置里的端口 → 宽限期后关闭
#   这样内核无论是用 ufw/iptables/nft 自己开的，还是根本没写防火墙代码（Xray），
#   只要它把端口 listen 起来，catSafety 就会补放行；它关掉监听，宽限期后回收。
CS_AUTOSCAN_FILE="${CS_AUTOSCAN_FILE:-$CS_ROOT/autoscan}"
# 宽限秒数来自上面的配置（默认 900）
CS_STALE_FILE="${CS_STALE_FILE:-$CS_ROOT/stale.tsv}"
CS_LAST_SCAN_FILE="${CS_LAST_SCAN_FILE:-$CS_ROOT/last-scan}"
CS_OWNERS_DIR="${CS_OWNERS_DIR:-$CS_ROOT/owners}"
CS_HOOKS_DIR="${CS_HOOKS_DIR:-$CS_ROOT/hooks}"

# ---------------------------- Docker 发布端口识别 ----------------------------
# Docker 的 DNAT/FORWARD 路径绕过 INPUT；这里只识别/告警，不假装 INPUT 规则能拦它。
# 输出 TSV: name host_ip host_port proto container_port
cs_docker_published() {
    have docker || return 0
    docker ps --format '{{.Names}}\t{{.Ports}}' 2>/dev/null | python3 -c '
import re, sys
pat = re.compile(r"^(?:((?:\[[0-9a-fA-F:]+\]|[0-9a-fA-F:.]+)):)?(\d+)->(\d+)/(tcp|udp)$")
for line in sys.stdin:
    line = line.rstrip("\n")
    if not line:
        continue
    name, _, ports = line.partition("\t")
    if not ports:
        continue
    for part in ports.split(","):
        part = part.strip()
        m = pat.match(part)
        if not m:
            continue
        ip = m.group(1) or "0.0.0.0"
        print("\t".join([name, ip, m.group(2), m.group(4), m.group(3)]))
' 2>/dev/null || true
}

cs_docker_ip_is_loopback() { # <ip>
    case "${1:-}" in
        127.*|::1|\[::1\]|::ffff:127.*) return 0 ;;
        *) return 1 ;;
    esac
}

cs_docker_port_published() { # <proto> <port> 任意发布地址（含 loopback）
    local proto="$1" port="$2" name ip hp pr cp
    while IFS=$'\t' read -r name ip hp pr cp; do
        [[ -n "$name" ]] || continue
        [[ "$pr" == "$proto" && "$hp" == "$port" ]] && return 0
    done < <(cs_docker_published)
    return 1
}

cs_docker_report() {
    local name ip hp pr cp n=0
    while IFS=$'\t' read -r name ip hp pr cp; do
        [[ -n "$name" ]] || continue
        n=$((n+1))
        if cs_docker_ip_is_loopback "$ip"; then
            printf '  %s: %s:%s/%s -> %s（仅回环，不公网暴露）\n' "$name" "$ip" "$hp" "$pr" "$cp"
        else
            printf '  %s: %s:%s/%s -> %s（绕过 INPUT；INPUT 规则无法拦截 Docker 发布端口）\n' "$name" "$ip" "$hp" "$pr" "$cp"
            printf '    建议: 仅回环发布 -p 127.0.0.1:%s:%s/%s，或显式配置 DOCKER-USER 策略\n' "$hp" "$cp" "$pr"
        fi
    done < <(cs_docker_published)
    (( n == 0 )) && printf '  （未发现 Docker 发布端口）\n'
    return 0
}

# 自动开放模式: report（默认，只报告）/ allow（只按显式 allowlist 放行）/ off
cs_autoscan_mode() {
    local v
    v=$(cat "$CS_AUTOSCAN_FILE" 2>/dev/null || echo report)
    v="${v%%[[:space:]]*}"
    case "$v" in
        0|off|no) echo off ;;
        1|on|allow|yes) echo allow ;;
        report|"") echo report ;;
        *) echo report ;;
    esac
}
cs_autoscan_on() { [[ "$(cs_autoscan_mode)" != "off" ]]; }
cs_autoscan_set() {
    local v
    case "${1:-}" in
        0|off|no) v=off ;;
        1|on|allow|yes) v=allow ;;
        report) v=report ;;
        *) return 1 ;;
    esac
    mkdir -p "$CS_ROOT"; printf '%s\n' "$v" >"$CS_AUTOSCAN_FILE"
}

cs_autoscan_allow_has() { # <tcp|udp> <port>
    local proto="$1" port="$2" f="$CS_AUTOSCAN_ALLOW_FILE" p spec _own a b
    [[ -r "$f" ]] || return 1
    while read -r p spec _own; do
        [[ -n "$p" ]] || continue
        case "$p" in \#*) continue ;; tcp|udp) ;; both) p="$proto" ;; *) continue ;; esac
        [[ "$p" == "$proto" ]] || continue
        if [[ "$spec" =~ ^([0-9]+)-([0-9]+)$ ]]; then
            a="${BASH_REMATCH[1]}"; b="${BASH_REMATCH[2]}"
            (( 10#$port >= 10#$a && 10#$port <= 10#$b )) && return 0
        elif [[ "$spec" =~ ^[0-9]+$ ]] && [[ "$spec" == "$port" ]]; then
            return 0
        fi
    done <"$f"
    return 1
}

cs_autoclose_on() { [[ "${CS_AUTO_CLOSE:-1}" != "0" ]] && [[ "$(cat "$CS_AUTOCLOSE_FILE" 2>/dev/null || echo 1)" != "0" ]]; }
cs_autoclose_set(){ mkdir -p "$CS_ROOT"; printf '%s\n' "$1" >"$CS_AUTOCLOSE_FILE"; }

# 只取**对外**监听：绑 127.0.0.1 / ::1 的不算（自动开放不应该为回环端口放行）
cs_tcp_listen_ports() {
    ss -Hltn 2>/dev/null | awk '{print $4}' \
        | grep -vE '^(127\.|\[::1\]|::1)' | sed 's/.*://' | grep -E '^[0-9]+$' | sort -nu
}
cs_udp_listen_ports() {
    ss -Huln 2>/dev/null | awk '{print $4}' \
        | grep -vE '^(127\.|\[::1\]|::1)' | sed 's/.*://' | grep -E '^[0-9]+$' | sort -nu
}
cs_listen_has() { # <tcp|udp> <port>
    local list
    if [[ "$1" == "tcp" ]]; then list=$(cs_tcp_listen_ports); else list=$(cs_udp_listen_ports); fi
    printf '%s\n' "$list" | grep -qx "$2"
}

cs_listen_family() { # <tcp|udp> <port> → v4|v6|both（按 ss 监听地址）
    local proto="$1" port="$2" line addr host v4=0 v6=0
    if [[ "$proto" == "tcp" ]]; then
        while IFS= read -r line; do
            addr=$(printf '%s\n' "$line" | awk '{print $4}')
            [[ "$addr" == *":${port}" ]] || continue
            host="${addr%:*}"
            case "$host" in
                127.*|"[::1]"|::1) continue ;;
                0.0.0.0) v4=1 ;;
                "[::]"|::) v6=1 ;;
                "*"|"") v4=1; v6=1 ;;
                *:*) v6=1 ;;
                *) v4=1 ;;
            esac
        done < <(ss -Hltn 2>/dev/null)
    else
        while IFS= read -r line; do
            addr=$(printf '%s\n' "$line" | awk '{print $4}')
            [[ "$addr" == *":${port}" ]] || continue
            host="${addr%:*}"
            case "$host" in
                127.*|"[::1]"|::1) continue ;;
                0.0.0.0) v4=1 ;;
                "[::]"|::) v6=1 ;;
                "*"|"") v4=1; v6=1 ;;
                *:*) v6=1 ;;
                *) v4=1 ;;
            esac
        done < <(ss -Huln 2>/dev/null)
    fi
    if (( v4 && v6 )); then echo both
    elif (( v6 )); then echo v6
    elif (( v4 )); then echo v4
    else echo both; fi
}

cs_stale_get() { # <owner> <proto> <port> → 秒数(相对 now) 或空
    [[ -f "$CS_STALE_FILE" ]] || return 0
    awk -F'\t' -v o="$1" -v p="$2" -v n="$3" '$1==o&&$2==p&&$3==n{print $4}' "$CS_STALE_FILE" 2>/dev/null
}
cs_stale_set() { # <owner> <proto> <port>
    mkdir -p "$CS_ROOT"
    cs_stale_del "$1" "$2" "$3"
    printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$(date +%s)" >>"$CS_STALE_FILE"
}
cs_stale_del() {
    [[ -f "$CS_STALE_FILE" ]] || return 0
    awk -F'\t' -v o="$1" -v p="$2" -v n="$3" '!($1==o&&$2==p&&$3==n)' "$CS_STALE_FILE" >"$CS_STALE_FILE.tmp.$$" 2>/dev/null \
        && mv -f "$CS_STALE_FILE.tmp.$$" "$CS_STALE_FILE" 2>/dev/null || rm -f "$CS_STALE_FILE.tmp.$$"
}

# 内核配置里的端口（用于判断"服务暂时没起，但配置还在"）
cs_owner_in_config() { # <owner> <port>
    local owner="$1" port="$2"
    case "$owner" in
        xray|mihomo|sing-box)
            cs_kernel_entries "$owner" | awk -v p="$port" '$2==p{f=1} END{exit(f?0:1)}' ;;
        share)    [[ -r /run/proxy-share-service/port ]] && tr -dc '0-9' </run/proxy-share-service/port | grep -qx "$port" ;;
        *) return 1 ;;
    esac
}

cs_lease_sweep() {
    [[ -f "$CS_LEDGER" ]] || return 0
    local now; now=$(date +%s)
    local rows=() owner proto port tag ts family lease range
    while IFS=$'\t' read -r owner proto port tag ts family lease range; do
        [[ -n "$owner" ]] || continue
        lease="${lease:-0}"
        [[ "$lease" =~ ^[0-9]+$ ]] || continue
        (( lease > 0 && lease <= now )) || continue
        [[ "$port" =~ ^[0-9]+$ ]] || continue
        cs_is_protected "$port" && continue
        rows+=("$owner|$proto|$port|${family:-both}|${range:-}")
    done <"$CS_LEDGER"
    local r
    for r in "${rows[@]}"; do
        IFS='|' read -r owner proto port family range <<<"$r"
        cs_close "$owner" "$proto" "$port" "$family" "$range" >/dev/null 2>&1 || true
    done
    (( ${#rows[@]} )) && cs_log "lease sweep: closed ${#rows[@]} expired record(s)"
    return 0
}

cs_autosync() {
    local now; now=$(date +%s)
    # 仅 guard 调用时限流；用户手动 `catSafety autosync` 仍然全量。
    if [[ "${CS_AUTOSYNC_THROTTLE:-0}" == "1" ]]; then
        local last=0
        [[ -f "$CS_LAST_SCAN_FILE" ]] && last=$(cat "$CS_LAST_SCAN_FILE" 2>/dev/null || echo 0)
        [[ "$last" =~ ^[0-9]+$ ]] || last=0
        if (( last > 0 && now - last < ${CS_AUTOSCAN_INTERVAL:-300} )); then
            return 0
        fi
    fi
    mkdir -p "$CS_ROOT"
    # 防并发：guard timer 与手动/开机恢复可能同时跑，对账会互相覆盖
    local _lock="$CS_ROOT/.autosync.lock"
    mkdir "$_lock" 2>/dev/null || return 3
    trap "rmdir '${_lock}' 2>/dev/null" RETURN
    date +%s >"$CS_LAST_SCAN_FILE" 2>/dev/null
    [[ "$(cs_enabled_get)" == "1" ]] || return 0
    local mode; mode=$(cs_autoscan_mode)
    [[ "$mode" == "off" ]] && return 0
    cs_lease_sweep >/dev/null 2>&1 || true

    local tcp udp opened=0 closed=0 kept=0 proto port owner tag ts family lease range
    tcp=$(cs_tcp_listen_ports)
    udp=$(cs_udp_listen_ports)
    local report_tmp="$CS_AUTOSCAN_REPORT_FILE.tmp.$$"
    : >"$report_tmp" 2>/dev/null || true

    # --- 1) 新监听端口：默认只报告；只有 allow 模式 + 显式 allowlist 才放行 ---
    for proto in tcp udp; do
        local list; [[ "$proto" == "tcp" ]] && list=$tcp || list=$udp
        for port in $list; do
            [[ "$port" =~ ^[0-9]+$ ]] || continue
            cs_is_protected "$port" && continue
            if cs_ledger_has_proto_port "$proto" "$port"; then continue; fi
            if cs_docker_port_published "$proto" "$port"; then
                printf '%s\t%s\tdocker-publish-bypass\n' "$proto" "$port" >>"$report_tmp"
                cs_log "autosync: skip docker-published $proto/$port (INPUT rules do not filter Docker)"
                continue
            fi
            if [[ "$mode" == "allow" ]] && cs_autoscan_allow_has "$proto" "$port"; then
                family=$(cs_listen_family "$proto" "$port")
                if cs_open auto "$proto" "$port" "autoscan" "$family" 0 "" >/dev/null 2>&1; then
                    opened=$((opened+1)); cs_log "auto-open(allowlist) $proto/$port family=$family"
                else
                    printf '%s\t%s\topen-failed\n' "$proto" "$port" >>"$report_tmp"
                fi
            else
                if [[ "$mode" == "report" ]]; then reason="report-only"
                else reason="not-allowlisted"; fi
                printf '%s\t%s\t%s\n' "$proto" "$port" "$reason" >>"$report_tmp"
            fi
        done
    done
    mv -f "$report_tmp" "$CS_AUTOSCAN_REPORT_FILE" 2>/dev/null || rm -f "$report_tmp"

    # --- 2) 账本对账：不监听且配置里也没有 → 宽限期后关闭 ---
    if cs_autoclose_on && [[ -f "$CS_LEDGER" ]]; then
        while IFS=$'\t' read -r owner proto port tag ts family lease range; do
            [[ "$port" =~ ^[0-9]+$ ]] || continue
            cs_is_protected "$port" && continue
            [[ "$owner" == "ssh" || "$owner" == "web" ]] && continue
            family="${family:-both}"; range="${range:-}"
            local alive=0
            case "$proto" in
                tcp)  cs_listen_has tcp "$port" && alive=1 ;;
                udp)  cs_listen_has udp "$port" && alive=1 ;;
                both|"") { cs_listen_has tcp "$port" || cs_listen_has udp "$port"; } && alive=1 ;;
            esac
            if (( ! alive )) && cs_owner_in_config "$owner" "$port"; then alive=1; fi
            if (( ! alive )) && cs_owner_manifest_has "$owner" "$port"; then alive=1; fi
            if (( alive )); then
                cs_stale_del "$owner" "$proto" "$port"; kept=$((kept+1)); continue
            fi
            local since; since=$(cs_stale_get "$owner" "$proto" "$port")
            [[ -n "$since" ]] || { cs_stale_set "$owner" "$proto" "$port"; continue; }
            if (( now - since >= CS_AUTO_GRACE )); then
                if cs_close "$owner" "$proto" "$port" "$family" "$range" >/dev/null 2>&1; then
                    closed=$((closed+1)); cs_log "auto-close $owner $proto/$port (stale)"
                    cs_stale_del "$owner" "$proto" "$port"
                fi
            fi
        done <"$CS_LEDGER"
    fi

    cs_autoclose_on && cs_sweep_stale_kernel_rules
    (( opened || closed )) && ok "自动端口对账: 新增 $opened, 回收 $closed, 保留 $kept"
    return 0
}

# 全量清扫：iptables 里带内核注释、但端口已不监听、也不在内核配置里的规则。
# 不依赖账本 —— 代理项目不走 catSafety 时，账本里可能没有这条记录。
cs_sweep_stale_kernel_rules() {
    local bin line proto port c owner
    for bin in iptables ip6tables; do
        have "$bin" || continue
        while IFS= read -r line; do
            proto=$(printf '%s' "$line" | grep -oE -- '-p (tcp|udp)' | awk '{print $2}')
            port=$(printf '%s' "$line" | grep -oE -- '--dport [0-9]+' | awk '{print $2}')
            c=$(printf '%s' "$line" | sed -n 's/.*--comment \([^ ]*\).*/\1/p')
            [[ -n "$proto" && -n "$port" ]] || continue
            cs_is_protected "$port" && continue
            cs_listen_has "$proto" "$port" && continue
            case "$c" in
                MIHOMO-Panel*) owner="mihomo" ;;
                SB-Panel*)     owner="sing-box" ;;
                Xray-Panel*)   owner="xray" ;;
                *)             continue ;;
            esac
            cs_owner_in_config "$owner" "$port" && continue
            cs_purge_kernel_rules "$port"
            cs_log "sweep stale kernel rule: $owner $proto/$port"
        done < <("$bin" -S INPUT 2>/dev/null | grep -- '--dport' \
                 | grep -E -- '--comment (MIHOMO-Panel|SB-Panel|Xray-Panel)')
    done
}

# ---------------------------- 外部项目联动（声明式 owner 清单） ----------------------------
# 其他项目**不需要关心**当前是 UFW 还是 nftables，只需要：
#   1) 写一份清单: /etc/catSafety/owners/<项目名>.ports
#         tcp 8080
#         udp 51820
#         both 443
#   2) 或者直接调: catSafety owner-set <项目名> tcp:8080 udp:51820
# catSafety 每分钟按清单放行/回收，切换后端时账本自动迁移。
# 这样"以后的项目"只有一个稳定接口，不依赖防火墙实现。

cs_owner_file() { printf '%s/%s.ports' "$CS_OWNERS_DIR" "${1:?}"; }

# 解析 owner 清单文件，输出: start proto range family
cs_manifest_entries() { # <file>
    local f="$1" line a b c _ full start proto rng fam
    [[ -r "$f" ]] || return 0
    while IFS= read -r line; do
        line="${line%%#*}"
        [[ -n "${line//[[:space:]]/}" ]] || continue
        read -r a b c _ <<<"$line"
        [[ -n "${a:-}" ]] || continue
        if [[ "$a" == "tcp" || "$a" == "udp" || "$a" == "both" ]]; then
            full="${a}:${b:-}"
        else
            full="$a"
        fi
        read -r start proto rng < <(cs_parse_port_spec "$full") || continue
        fam="both"
        case "${c:-}" in v4|v6|both) fam="$c" ;; esac
        printf '%s|%s|%s|%s\n' "$start" "$proto" "${rng:-}" "$fam"
    done <"$f"
}

cs_owner_manifest_has() { # <owner> <port> [proto] [family]
    local f start proto rng fam
    f=$(cs_owner_file "$1" 2>/dev/null) || return 1
    [[ -f "$f" ]] || return 1
    while IFS='|' read -r start proto rng fam; do
        [[ -n "$start" ]] || continue
        if [[ -n "$rng" ]]; then
            cs_port_in_range "$2" "$rng" && return 0
        else
            [[ "$start" == "$2" ]] && return 0
        fi
    done < <(cs_manifest_entries "$f")
    return 1
}

cs_owner_manifest_has_exact() { # <owner> <proto> <start> <family> <range>
    local f start proto rng fam
    f=$(cs_owner_file "$1" 2>/dev/null) || return 1
    [[ -f "$f" ]] || return 1
    while IFS='|' read -r start proto rng fam; do
        [[ "$start" == "$3" && "$proto" == "$2" && "$rng" == "${5:-}" && "$fam" == "${4:-both}" ]] && return 0
    done < <(cs_manifest_entries "$f")
    return 1
}

# 清理"内核项目留下、但端口已经不监听"的 iptables 规则。
# 为什么需要: 代理项目没有改动（用户要求），它们删节点时可能不回收 iptables；
# 在 UFW 后端下，这些残留 ACCEPT 会绕过 ufw 的 deny，端口看起来还开着。
# 只删带明确内核注释的规则，且只对"已判定失效"的端口调用。
cs_purge_kernel_rules() { # <port>
    local port="$1" bin line
    [[ "$port" =~ ^[0-9]+$ ]] || return 0
    for bin in iptables ip6tables; do
        have "$bin" || continue
        while :; do
            line=$("$bin" -S INPUT 2>/dev/null \
                | grep -- "--dport ${port} " \
                | grep -E -- '--comment (MIHOMO-Panel|SB-Panel|Xray-Panel)' \
                | head -1)
            [[ -n "$line" ]] || break
            line="${line/-A INPUT /-D INPUT }"
            "$bin" $line 2>/dev/null || break
            cs_log "purge stale kernel iptables rule: $port"
        done
    done
}

cs_owners_sync() {
    [[ -d "$CS_OWNERS_DIR" ]] || return 0
    local f owner proto port tag ts family lease range desired opened closed n start rng fam
    for f in "$CS_OWNERS_DIR"/*.ports; do
        [[ -f "$f" ]] || continue
        owner=$(basename "$f" .ports)
        cs_owner_name_ok "$owner" || { warn "跳过非法 owner 名: $owner"; continue; }
        cs_owner_reserved "$owner" && { warn "跳过保留 owner 名: $owner"; continue; }
        opened=0; closed=0; n=0
        # 放行清单里新增的
        while IFS='|' read -r start proto rng fam; do
            [[ -n "$start" && -n "$proto" ]] || continue
            cs_is_protected "$start" && continue
            [[ -n "$rng" ]] && cs_range_hits_protected "$rng" && continue
            n=$((n+1))
            if ! cs_ledger_has_exact "$owner" "$proto" "$start" "$fam" "$rng"; then
                cs_open "$owner" "$proto" "$start" "manifest" "$fam" 0 "$rng" >/dev/null 2>&1 && opened=$((opened+1))
            fi
        done < <(cs_manifest_entries "$f")
        # 回收清单里删掉的（只动 owner 自己、tag=manifest 的）
        if [[ -f "$CS_LEDGER" ]]; then
            while IFS=$'\t' read -r o proto port tag ts family lease range; do
                [[ "$o" == "$owner" && "$tag" == "manifest" ]] || continue
                family="${family:-both}"; range="${range:-}"
                cs_owner_manifest_has_exact "$owner" "$proto" "$port" "$family" "$range" && continue
                cs_close "$owner" "$proto" "$port" "$family" "$range" >/dev/null 2>&1 && closed=$((closed+1))
            done <"$CS_LEDGER"
        fi
        (( opened || closed )) && ok "owner [$owner]: 放行 $opened，回收 $closed（清单 $n 条）"
    done
    return 0
}

cs_owner_set() { # <owner> <tcp:8080|udp:51820|8080> ...
    local owner="${1:?owner}"; shift
    cs_owner_name_ok "$owner" || { err "owner 名只能是字母数字._-"; return 1; }
    cs_owner_reserved "$owner" && { err "owner 名保留: $owner"; return 1; }
    mkdir -p "$CS_OWNERS_DIR"
    local f; f=$(cs_owner_file "$owner")
    : >"$f.tmp.$$"
    local spec proto port rng start
    for spec in "$@"; do
        read -r start proto rng < <(cs_parse_port_spec "$spec") || { err "端口/协议不对: $spec"; rm -f "$f.tmp.$$"; return 1; }
        port="${rng:-$start}"
        printf '%s %s\n' "$proto" "$port" >>"$f.tmp.$$"
    done
    mv -f "$f.tmp.$$" "$f"
    ok "已更新清单 $f"
    cs_owners_sync
}

cs_owner_clear() { # <owner>
    local owner="${1:?owner}" f; f=$(cs_owner_file "$owner")
    rm -f "$f"
    if [[ -f "$CS_LEDGER" ]]; then
        local o proto port tag ts family lease range
        while IFS=$'\t' read -r o proto port tag ts family lease range; do
            [[ "$o" == "$owner" ]] || continue
            cs_close "$owner" "$proto" "$port" "${family:-both}" "${range:-}" >/dev/null 2>&1 || true
        done <"$CS_LEDGER"
    fi
    ok "已清除 owner [$owner] 的清单和端口"
}

# ---------------------------- 后端切换（保留账本） ----------------------------
cs_run_hook() { # <name> <args...>
    local h="$CS_HOOKS_DIR/$1"; shift
    [[ -x "$h" ]] || return 0
    "$h" "$@" >/dev/null 2>&1 || warn "hook $(basename "$h") 返回非 0"
}

cs_switch() { # <ufw|nft|iptables>
    local new="${1:-}" old; old=$(cs_backend_get)
    case "$new" in ufw|nft|iptables|firewalld) ;; *) err "未知后端: $new"; return 1 ;; esac
    [[ "$new" == "$old" ]] && { info "后端已经是 $new"; return 0; }
    cs_run_hook pre-switch "$old" "$new"
    local was_enabled; was_enabled=$(cs_enabled_get)
    # 先停旧的（账本不动）
    cs_disable >/dev/null 2>&1 || true
    cs_backend_set "$new" || return 1
    if [[ "$was_enabled" == "1" ]]; then
        cs_enabled_set 1
        if ! cs_enable; then
            err "切换到 $new 失败，回退到 $old"
            cs_backend_set "$old"
            cs_enabled_set 1
            cs_enable >/dev/null 2>&1 || cs_panic >/dev/null 2>&1
            return 1
        fi
    else
        info "后端已切换为 $new（当前未启用）"
    fi
    cs_run_hook post-switch "$old" "$new"
    # 让系统里可能存在的开机单元也跟着迁移
    cs_install_restore_unit >/dev/null 2>&1 || true
    ok "后端切换: $old → $new（账本保留，端口已按新后端重放）"
}

# ---------------------------- 给其它项目的稳定接口（JSON v1/v2） ----------------------------
cs_status_json_v1() {
    local be en ssh ledger owners guard f2b auto
    be=$(cs_backend_get); en=$(cs_enabled_get)
    ssh=$(cs_ssh_ports | paste -sd, -)
    ledger=$([[ -f "$CS_LEDGER" ]] && wc -l <"$CS_LEDGER" || echo 0)
    owners=0; [[ -d "$CS_OWNERS_DIR" ]] && owners=$(ls -1 "$CS_OWNERS_DIR"/*.ports 2>/dev/null | wc -l)
    guard=$(systemctl is-active catSafety-guard.timer 2>/dev/null | head -n1); [[ -n "$guard" ]] || guard=inactive
    f2b=$(systemctl is-active fail2ban 2>/dev/null | head -n1); [[ -n "$f2b" ]] || f2b=inactive
    auto=$([[ "$(cs_autoscan_mode)" == "allow" ]] && echo 1 || echo 0)
    printf '{"version":"%s","backend":"%s","enabled":%s,"ssh_ports":[%s],"ledger":%s,"owners":%s,"guard":"%s","fail2ban":"%s","autoscan":%s}\n' \
        "$CS_VERSION" "$be" "$([[ "$en" == 1 ]] && echo true || echo false)" \
        "$(printf '%s' "$ssh" | sed 's/[^0-9,]/ /g; s/ *, */,/g')" \
        "$ledger" "$owners" "$guard" "$f2b" "$auto"
}

cs_cap_bool() { # <v4|v6> → 1/0
    if cs_backend_supports_family "$1" >/dev/null 2>&1; then echo 1; else echo 0; fi
}

# TSV: owner proto port range family lease tag created state listening rule_ok
cs_ports_status_tsv() {
    local tcp udp now owner proto port tag ts family lease range rule_ok listen state
    [[ -f "$CS_LEDGER" ]] || return 0
    now=$(date +%s)
    tcp=$(cs_tcp_listen_ports); udp=$(cs_udp_listen_ports)
    while IFS=$'\t' read -r owner proto port tag ts family lease range; do
        [[ -n "$owner" ]] || continue
        family="${family:-both}"; lease="${lease:-0}"; range="${range:-}"
        rule_ok=0; cs_rule_ok_for "$proto" "$port" "$family" "$range" >/dev/null 2>&1 && rule_ok=1
        listen=0
        if [[ "$proto" == "tcp" || "$proto" == "both" ]]; then
            printf '%s\n' "$tcp" | grep -qx "$port" && listen=1
        fi
        if [[ "$proto" == "udp" || "$proto" == "both" ]]; then
            printf '%s\n' "$udp" | grep -qx "$port" && listen=1
        fi
        state=active
        if [[ "$lease" =~ ^[0-9]+$ ]] && (( lease > 0 && lease <= now )); then state=expired
        elif (( ! rule_ok )); then state=drift; fi
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$owner" "$proto" "$port" "$range" "$family" "$lease" "$tag" "$ts" "$state" "$listen" "$rule_ok"
    done <"$CS_LEDGER"
}

# TSV: proto port reason
cs_unmanaged_listeners_tsv() {
    local proto port list reason
    for proto in tcp udp; do
        [[ "$proto" == tcp ]] && list=$(cs_tcp_listen_ports) || list=$(cs_udp_listen_ports)
        for port in $list; do
            [[ "$port" =~ ^[0-9]+$ ]] || continue
            cs_is_protected "$port" && continue
            cs_ledger_has_proto_port "$proto" "$port" && continue
            if cs_docker_port_published "$proto" "$port"; then reason=docker-publish-bypass
            else reason=unmanaged; fi
            printf '%s\t%s\t%s\n' "$proto" "$port" "$reason"
        done
    done
}

cs_docker_warnings_tsv() {
    local name ip hp pr cp
    while IFS=$'\t' read -r name ip hp pr cp; do
        [[ -n "$name" ]] || continue
        cs_docker_ip_is_loopback "$ip" && continue
        printf 'Docker publishes %s %s:%s/%s -> %s; INPUT rules do not filter Docker published ports. Re-publish on 127.0.0.1 or add DOCKER-USER rules.\n' \
            "$name" "$ip" "$hp" "$pr" "$cp"
    done < <(cs_docker_published)
}

cs_json_emit() { # <status|verify|plan|diff|manifest>
    local mode="$1" be en ssh ledger owners guard f2b
    be=$(cs_backend_get); en=$(cs_enabled_get)
    ssh=$(cs_ssh_ports | paste -sd, -)
    ledger=$([[ -f "$CS_LEDGER" ]] && wc -l <"$CS_LEDGER" || echo 0)
    owners=0; [[ -d "$CS_OWNERS_DIR" ]] && owners=$(ls -1 "$CS_OWNERS_DIR"/*.ports 2>/dev/null | wc -l)
    guard=$(systemctl is-active catSafety-guard.timer 2>/dev/null | head -n1); [[ -n "$guard" ]] || guard=inactive
    f2b=$(systemctl is-active fail2ban 2>/dev/null | head -n1); [[ -n "$f2b" ]] || f2b=inactive
    local ports_tsv docker_tsv unmanaged_tsv checks_tsv actions_tsv warnings_tsv
    ports_tsv=$(cs_ports_status_tsv)
    docker_tsv=$(cs_docker_published)
    unmanaged_tsv=$(cs_unmanaged_listeners_tsv)
    warnings_tsv=$(cs_docker_warnings_tsv)
    checks_tsv="${CS_J_CHECKS_TSV:-}"
    actions_tsv="${CS_J_ACTIONS_TSV:-}"
    CS_J_MODE="$mode" CS_J_VERSION="$CS_VERSION" CS_J_BACKEND="$be" CS_J_ENABLED="$en" \
    CS_J_SSH="$ssh" CS_J_LEDGER_COUNT="$ledger" CS_J_OWNERS="$owners" \
    CS_J_GUARD="$guard" CS_J_F2B="$f2b" CS_J_AUTOSCAN_MODE="$(cs_autoscan_mode)" \
    CS_J_CAP_V4="$(cs_cap_bool v4)" CS_J_CAP_V6="$(cs_cap_bool v6)" \
    CS_J_PORTS_TSV="$ports_tsv" CS_J_DOCKER_TSV="$docker_tsv" \
    CS_J_UNMANAGED_TSV="$unmanaged_tsv" CS_J_CHECKS_TSV="$checks_tsv" \
    CS_J_ACTIONS_TSV="$actions_tsv" CS_J_WARNINGS_TSV="$warnings_tsv" \
    python3 - <<'PY'
import json, os, sys

def env(k, d=""):
    return os.environ.get(k, d)

def rows(k):
    raw = env(k)
    return [ln.split("\t") for ln in raw.splitlines() if ln != ""]

def as_int(v):
    try:
        return int(v)
    except Exception:
        return v

def ports():
    out = []
    for r in rows("CS_J_PORTS_TSV"):
        r = (r + [""] * 11)[:11]
        owner, proto, port, rng, fam, lease, tag, created, state, listen, rule = r
        lease_i = as_int(lease) if str(lease).isdigit() else 0
        out.append({
            "owner": owner,
            "proto": proto,
            "port": as_int(port),
            "range": rng or None,
            "family": fam,
            "lease": lease_i,
            "lease_expires_at": lease_i or None,
            "tag": tag,
            "created_at": as_int(created),
            "state": state,
            "listening": listen == "1",
            "rule_ok": rule == "1",
            "source": tag,
        })
    return out

def unmanaged():
    out = []
    for r in rows("CS_J_UNMANAGED_TSV"):
        r = (r + [""] * 3)[:3]
        out.append({"proto": r[0], "port": as_int(r[1]), "reason": r[2]})
    return out

def docker():
    pub = []
    warn = []
    for r in rows("CS_J_DOCKER_TSV"):
        r = (r + [""] * 5)[:5]
        name, ip, hp, pr, cp = r
        loop = ip.startswith("127.") or ip in ("::1", "[::1]") or ip.startswith("::ffff:127.")
        pub.append({
            "name": name, "host_ip": ip, "host_port": as_int(hp), "proto": pr,
            "container_port": as_int(cp), "loopback": loop, "bypass_input": not loop,
        })
        if not loop:
            warn.append("Docker publishes %s %s:%s/%s -> %s; INPUT rules do not filter Docker published ports. Re-publish on 127.0.0.1 or add DOCKER-USER rules." % (name, ip, hp, pr, cp))
    return {
        "published": pub,
        "warnings": warn,
        "advice": "Docker published ports bypass INPUT; re-publish on 127.0.0.1 or add DOCKER-USER rules.",
    }

def actions():
    out = []
    for r in rows("CS_J_ACTIONS_TSV"):
        r = (r + [""] * 8)[:8]
        out.append({
            "action": r[0], "owner": r[1], "proto": r[2], "port": as_int(r[3]),
            "range": r[4] or None, "family": r[5], "tag": r[6], "reason": r[7],
        })
    return out

def warnings():
    raw = env("CS_J_WARNINGS_TSV")
    out = [ln for ln in raw.splitlines() if ln]
    out += docker()["warnings"]
    return out

def checks():
    out = []
    for r in rows("CS_J_CHECKS_TSV"):
        r = (r + [""] * 3)[:3]
        out.append({"name": r[0], "ok": r[1] == "1", "detail": r[2]})
    return out

mode = env("CS_J_MODE", "status")
ssh_ports = [int(x) for x in env("CS_J_SSH").split(",") if x.strip().isdigit()]
base = {
    "schema": 2,
    "version": env("CS_J_VERSION"),
    "backend": env("CS_J_BACKEND"),
    "enabled": env("CS_J_ENABLED") == "1",
    "ssh_ports": ssh_ports,
    "ledger": as_int(env("CS_J_LEDGER_COUNT", "0")) if env("CS_J_LEDGER_COUNT", "0").isdigit() else 0,
    "owners": as_int(env("CS_J_OWNERS", "0")) if env("CS_J_OWNERS", "0").isdigit() else 0,
    "guard": env("CS_J_GUARD"),
    "fail2ban": env("CS_J_F2B"),
    "autoscan": env("CS_J_AUTOSCAN_MODE") == "allow",
    "autoscan_mode": env("CS_J_AUTOSCAN_MODE"),
    "capabilities": {
        "backend": env("CS_J_BACKEND"),
        "family": {"v4": env("CS_J_CAP_V4") == "1", "v6": env("CS_J_CAP_V6") == "1"},
    },
    "docker": docker(),
    "unmanaged_listeners": unmanaged(),
}
if mode == "status":
    out = dict(base)
    out["ports"] = ports()
    out["warnings"] = warnings()
elif mode == "verify":
    cs = checks()
    out = dict(base)
    out.update({
        "mode": "verify",
        "ok": bool(cs) and all(c["ok"] for c in cs),
        "checks": cs,
        "failures": [c["name"] for c in cs if not c["ok"]],
        "warnings": warnings(),
    })
elif mode == "plan":
    acts = actions()
    out = dict(base)
    out.update({
        "mode": "plan",
        "ok": True,
        "actions": acts,
        "action_count": len(acts),
        "warnings": warnings(),
    })
elif mode == "diff":
    acts = actions()
    out = dict(base)
    out.update({
        "mode": "diff",
        "ok": len(acts) == 0,
        "actions": acts,
        "action_count": len(acts),
        "warnings": warnings(),
    })
elif mode == "manifest":
    out = dict(base)
    out.update({
        "mode": "manifest",
        "foreign": env("CS_J_FOREIGN"),
        "nft_inet_filter": env("CS_J_NFT_FILTER") == "1",
        "kernel_ports": {
            "xray": as_int(env("CS_J_KX", "0")),
            "mihomo": as_int(env("CS_J_KM", "0")),
            "sing-box": as_int(env("CS_J_KS", "0")),
        },
        "legacy_rows": as_int(env("CS_J_LEGACY", "0")),
    })
else:
    out = dict(base)
print(json.dumps(out, ensure_ascii=False, separators=(",", ":")))
PY
}

cs_status_json_v2() { cs_json_emit status; }
cs_status_json() { cs_status_json_v2; }

cs_verify_checks_tsv() {
    local be fam ok p pr pt owner proto port tag ts family lease range
    be=$(cs_backend_get)
    if [[ "$(cs_enabled_get)" == "1" ]]; then ok=1; else ok=0; fi
    printf 'firewall.enabled\t%s\tbackend=%s enabled=%s\n' "$ok" "$be" "$(cs_enabled_get)"
    for fam in v4 v6; do
        ok=0; cs_backend_supports_family "$fam" >/dev/null 2>&1 && ok=1
        printf 'capability.%s\t%s\tbackend=%s can cover %s\n' "$fam" "$ok" "$be" "$fam"
    done
    while read -r p; do
        [[ -n "$p" ]] || continue
        ok=0; cs_rule_exists tcp "$p" both >/dev/null 2>&1 && ok=1
        printf 'ssh.%s\t%s\ttcp/%s family=both\n' "$p" "$ok" "$p"
    done < <(cs_ssh_ports)
    while read -r pr pt; do
        [[ -n "$pr" && -n "$pt" ]] || continue
        ok=0; cs_rule_exists "$pr" "$pt" both >/dev/null 2>&1 && ok=1
        printf 'web.%s.%s\t%s\tlistening web port %s/%s family=both\n' "$pr" "$pt" "$ok" "$pr" "$pt"
    done < <(cs_web_rules)
    if [[ -f "$CS_LEDGER" ]]; then
        while IFS=$'\t' read -r owner proto port tag ts family lease range; do
            [[ -n "$owner" && "$port" =~ ^[0-9]+$ ]] || continue
            family="${family:-both}"; range="${range:-}"
            ok=0; cs_rule_ok_for "$proto" "$port" "$family" "$range" >/dev/null 2>&1 && ok=1
            printf 'ledger.%s.%s.%s.%s\t%s\trange=%s family=%s\n' "$owner" "$proto" "$port" "$family" "$ok" "${range:-single}" "$family"
        done <"$CS_LEDGER"
    fi
}

cs_verify() { # [--json]
    local json=0 a
    for a in "$@"; do [[ "$a" == "--json" ]] && json=1; done
    local checks_tsv; checks_tsv=$(cs_verify_checks_tsv)
    local ok=1
    if ! printf '%s\n' "$checks_tsv" | awk -F'\t' '$2!="1"{bad=1} END{exit(bad?1:0)}'; then ok=0; fi
    if (( json )); then
        CS_J_CHECKS_TSV="$checks_tsv" cs_json_emit verify
    else
        echo "后端: $(cs_backend_get)  启用: $(cs_enabled_get)"
        printf '%s\n' "$checks_tsv" | while IFS=$'\t' read -r name rc detail; do
            if [[ "$rc" == "1" ]]; then echo "  OK   $name  ($detail)"; else echo "  FAIL $name  ($detail)"; fi
        done
        (( ok )) && echo "VERIFY OK" || echo "VERIFY FAILED"
    fi
    (( ok ))
}

cs_plan_actions_tsv() {
    local actions="" f owner start proto rng fam exact=0 rule_ok=0
    local tag ts family lease range port
    if [[ -d "$CS_OWNERS_DIR" ]]; then
        for f in "$CS_OWNERS_DIR"/*.ports; do
            [[ -f "$f" ]] || continue
            owner=$(basename "$f" .ports)
            while IFS='|' read -r start proto rng fam; do
                [[ -n "$start" && -n "$proto" ]] || continue
                exact=0; cs_ledger_has_exact "$owner" "$proto" "$start" "$fam" "$rng" && exact=1
                if (( ! exact )); then
                    actions+=$(printf 'open\t%s\t%s\t%s\t%s\t%s\tmanifest\tmanifest-missing\n' "$owner" "$proto" "$start" "$rng" "$fam")$'\n'
                fi
            done < <(cs_manifest_entries "$f")
        done
    fi
    if [[ -f "$CS_LEDGER" ]]; then
        local now; now=$(date +%s)
        while IFS=$'\t' read -r owner proto port tag ts family lease range; do
            [[ -n "$owner" && "$port" =~ ^[0-9]+$ ]] || continue
            family="${family:-both}"; range="${range:-}"
            rule_ok=0; cs_rule_ok_for "$proto" "$port" "$family" "$range" >/dev/null 2>&1 && rule_ok=1
            if (( ! rule_ok )); then
                actions+=$(printf 'apply\t%s\t%s\t%s\t%s\t%s\t%s\trule-missing\n' "$owner" "$proto" "$port" "$range" "$family" "$tag")$'\n'
            fi
            if [[ "$lease" =~ ^[0-9]+$ ]] && (( lease > 0 && lease <= now )); then
                actions+=$(printf 'close\t%s\t%s\t%s\t%s\t%s\t%s\tlease-expired\n' "$owner" "$proto" "$port" "$range" "$family" "$tag")$'\n'
            fi
            if [[ "$tag" == "manifest" && -f "$CS_OWNERS_DIR/$owner.ports" ]]; then
                if ! cs_owner_manifest_has_exact "$owner" "$proto" "$port" "$family" "$range"; then
                    actions+=$(printf 'close\t%s\t%s\t%s\t%s\t%s\t%s\tmanifest-removed\n' "$owner" "$proto" "$port" "$range" "$family" "$tag")$'\n'
                fi
            fi
        done <"$CS_LEDGER"
    fi
    [[ -n "$actions" ]] && printf '%s' "$actions" | sort -u
}

cs_diff_actions_tsv() {
    local actions="" owner proto port tag ts family lease range rule_ok alive
    local now; now=$(date +%s)
    if [[ -f "$CS_LEDGER" ]]; then
        while IFS=$'\t' read -r owner proto port tag ts family lease range; do
            [[ -n "$owner" && "$port" =~ ^[0-9]+$ ]] || continue
            family="${family:-both}"; range="${range:-}"
            rule_ok=0; cs_rule_ok_for "$proto" "$port" "$family" "$range" >/dev/null 2>&1 && rule_ok=1
            (( rule_ok )) || actions+=$(printf 'missing-rule\t%s\t%s\t%s\t%s\t%s\t%s\tledger-has-rule-missing\n' "$owner" "$proto" "$port" "$range" "$family" "$tag")$'\n'
            if [[ "$lease" =~ ^[0-9]+$ ]] && (( lease > 0 && lease <= now )); then
                actions+=$(printf 'lease-expired\t%s\t%s\t%s\t%s\t%s\t%s\tlease\n' "$owner" "$proto" "$port" "$range" "$family" "$tag")$'\n'
            fi
            alive=0
            if [[ "$proto" == "tcp" || "$proto" == "both" ]]; then cs_listen_has tcp "$port" && alive=1; fi
            if [[ "$proto" == "udp" || "$proto" == "both" ]]; then cs_listen_has udp "$port" && alive=1; fi
            cs_owner_in_config "$owner" "$port" && alive=1
            cs_owner_manifest_has "$owner" "$port" && alive=1
            if (( ! alive )); then
                actions+=$(printf 'stale-ledger\t%s\t%s\t%s\t%s\t%s\t%s\tnot-listening-not-configured\n' "$owner" "$proto" "$port" "$range" "$family" "$tag")$'\n'
            fi
        done <"$CS_LEDGER"
    fi
    local proto pr port reason
    while IFS=$'\t' read -r pr port reason; do
        [[ -n "$pr" ]] || continue
        actions+=$(printf 'unmanaged-listener\t-\t%s\t%s\t\t-\tautoscan\t%s\n' "$pr" "$port" "$reason")$'\n'
    done < <(cs_unmanaged_listeners_tsv)
    [[ -n "$actions" ]] && printf '%s' "$actions" | sort -u
}

cs_plan_report() { # [--json]
    local json=0 a actions
    for a in "$@"; do [[ "$a" == "--json" ]] && json=1; done
    actions=$(cs_plan_actions_tsv)
    if (( json )); then CS_J_ACTIONS_TSV="$actions" cs_json_emit plan; else
        echo "PLAN (只读；不写入任何规则)"
        if [[ -n "$actions" ]]; then printf '%s\n' "$actions" | while IFS=$'\t' read -r act owner proto port range fam tag reason; do
            echo "  $act owner=$owner $proto/$port range=${range:--} family=$fam tag=$tag reason=$reason"
        done; else echo "  （无待执行动作）"; fi
        cs_unmanaged_listeners_tsv | while IFS=$'\t' read -r pr port reason; do
            echo "  listener $pr/$port reason=$reason"
        done
        cs_docker_report
    fi
    return 0
}

cs_diff_report() { # [--json]
    local json=0 a actions
    for a in "$@"; do [[ "$a" == "--json" ]] && json=1; done
    actions=$(cs_diff_actions_tsv)
    if (( json )); then CS_J_ACTIONS_TSV="$actions" cs_json_emit diff; else
        echo "DIFF (只读对照：账本/规则/监听/Docker)"
        if [[ -n "$actions" ]]; then printf '%s\n' "$actions" | while IFS=$'\t' read -r act owner proto port range fam tag reason; do
            echo "  $act owner=$owner $proto/$port range=${range:--} family=$fam reason=$reason"
        done; else echo "  OK：无漂移"; fi
        cs_docker_report
    fi
    return 0
}

cs_takeover_manifest_json() {
    local be; be=$(cs_backend_get)
    local kx km ks nf=0 leg
    kx=$(cs_kernel_ports xray | wc -w); km=$(cs_kernel_ports mihomo | wc -w); ks=$(cs_kernel_ports sing-box | wc -w)
    if [[ "$be" == "nft" ]] && have nft && nft list table inet filter >/dev/null 2>&1; then nf=1; fi
    leg=$(awk -F'\t' '$1=="legacy"{n++} END{print n+0}' "$CS_LEDGER" 2>/dev/null || echo 0)
    CS_J_FOREIGN="$(cs_foreign_list)" CS_J_NFT_FILTER="$nf" CS_J_KX="$kx" CS_J_KM="$km" CS_J_KS="$ks" CS_J_LEGACY="$leg" cs_json_emit manifest
}

# ---------------------------- 第三方接管 ----------------------------
cs_backup() {
    local ts dir
    ts=$(date +%Y%m%d-%H%M%S)
    dir="$CS_BACKUP/$ts"
    mkdir -p "$dir" || return 1
    {
        have iptables && iptables-save >"$dir/iptables.v4" 2>/dev/null || true
        have ip6tables && ip6tables-save >"$dir/ip6tables.v6" 2>/dev/null || true
        have nft && nft list ruleset >"$dir/nft.ruleset" 2>/dev/null || true
        have ufw && ufw status numbered >"$dir/ufw.status" 2>/dev/null || true
        crontab -l >"$dir/crontab.txt" 2>/dev/null || true
        tar -czf "$dir/etc-fw.tar.gz" /etc/ufw /etc/nftables.conf /etc/nftables.d /etc/iptables /etc/fail2ban 2>/dev/null || true
        cp -a "$CS_LEDGER" "$dir/ledger.tsv" 2>/dev/null || true
        cp -a "$CS_ROOT" "$dir/catSafety-root" 2>/dev/null || true
    } >/dev/null 2>&1
    cs_log "backup -> $dir"
    printf '%s' "$dir"
}

cs_import_existing() { # 把现有放行规则导入账本（owner=legacy）
    local n=0 proto port range dspec line bin family
    # iptables / ip6tables：分别导入，保留真实 family
    for bin in iptables ip6tables; do
        have "$bin" || continue
        [[ "$bin" == "iptables" ]] && family=v4 || family=v6
        while IFS= read -r line; do
            [[ "$line" == *"-j ACCEPT"* ]] || continue
            [[ "$line" == *"catSafety-"* ]] && continue
            proto=$(printf '%s' "$line" | grep -oE -- '-p (tcp|udp)' | awk '{print $2}')
            dspec=$(printf '%s' "$line" | grep -oE -- '--dport [0-9]+(:[0-9]+)?' | head -1 | awk '{print $2}')
            [[ -n "$proto" && -n "$dspec" ]] || continue
            if [[ "$dspec" == *:* ]]; then
                port="${dspec%%:*}"; range="${dspec/:/-}"; range="${port}-${dspec##*:}"
            else
                port="$dspec"; range=""
            fi
            cs_is_protected "$port" && continue
            [[ -n "$range" ]] && cs_range_hits_protected "$range" && continue
            cs_ledger_add legacy "$proto" "$port" "imported-$bin" "$family" 0 "$range"
            n=$((n+1))
        done < <("$bin" -S INPUT 2>/dev/null | grep -- '--dport' | grep -- '-j ACCEPT')
    done
    # ufw
    if have ufw && ufw status 2>/dev/null | grep -q '^Status: active'; then
        while IFS= read -r line; do
            [[ "$line" == *"ALLOW"* ]] || continue
            [[ "$line" == *"catSafety-"* ]] && continue
            spec=$(printf '%s\n' "$line" | awk '{print $1}')
            port="${spec%%/*}"; proto="${spec##*/}"
            [[ "$port" =~ ^[0-9]+(:[0-9]+)?$ && ( "$proto" == "tcp" || "$proto" == "udp" ) ]] || continue
            if [[ "$port" == *:* ]]; then
                range="${port%%:*}-${port##*:}"; port="${port%%:*}"
            else
                range=""
            fi
            family=both
            if [[ "$line" == *"(v6)"* || "$line" == *"::/0"* ]]; then family=v6
            elif [[ "$line" == *"0.0.0.0/0"* ]]; then family=v4; fi
            cs_is_protected "$port" && continue
            [[ -n "$range" ]] && cs_range_hits_protected "$range" && continue
            cs_ledger_add legacy "$proto" "$port" "imported-ufw" "$family" 0 "$range"
            n=$((n+1))
        done < <(ufw status 2>/dev/null | awk '$2=="ALLOW"{print $0}')
    fi
    # nft（排除本工具自己的表）
    if have nft; then
        while IFS= read -r line; do
            [[ "$line" == *"accept"* ]] || continue
            [[ "$line" == *"catSafety-"* ]] && continue
            proto=$(printf '%s' "$line" | grep -oE -- '(tcp|udp) dport' | awk '{print $1}' | head -1)
            dspec=$(printf '%s' "$line" | grep -oE -- '(tcp|udp) dport [0-9]+(-[0-9]+)?' | awk '{print $3}' | head -1)
            [[ -n "$proto" && -n "$dspec" ]] || continue
            if [[ "$dspec" == *-* ]]; then
                port="${dspec%%-*}"; range="$dspec"
            else
                port="$dspec"; range=""
            fi
            family=both
            case "$line" in
                *"meta nfproto ipv4"*) family=v4 ;;
                *"meta nfproto ipv6"*) family=v6 ;;
            esac
            cs_is_protected "$port" && continue
            [[ -n "$range" ]] && cs_range_hits_protected "$range" && continue
            cs_ledger_add legacy "$proto" "$port" "imported-nft" "$family" 0 "$range"
            n=$((n+1))
        done < <(nft list ruleset 2>/dev/null)
    fi
    ok "已导入现有放行规则 $n 条（owner=legacy，可追溯）"
}

# 把当前**正在监听**的非回环端口导入账本（owner=legacy）。
# 目的: 接管/启用前先保证"原来能访问的东西不会因为新策略被关掉"。
# 这一步比解析别人规则更可靠 —— 监听才是事实。
# 删除"端口已有明确归属、却还挂着 legacy"的重复账目
cs_ledger_prune_legacy() {
    [[ -f "$CS_LEDGER" ]] || return 0
    local n; n=$(awk -F'\t' '$1=="legacy"{print $3}' "$CS_LEDGER" | sort -u | wc -l)
    awk -F'\t' 'NR==FNR{ if ($1!="legacy") own[$3]=1; next }
        !($1=="legacy" && ($3 in own))' "$CS_LEDGER" "$CS_LEDGER" >"$CS_LEDGER.tmp" \
        && mv -f "$CS_LEDGER.tmp" "$CS_LEDGER"
    ok "已清理 legacy 重复账目（原 legacy 端口 $n 个）"
}

cs_import_listening() {
    local n=0 p addr proto family host
    while read -r proto addr; do
        [[ -n "$addr" ]] || continue
        p="${addr##*:}"
        [[ "$p" =~ ^[0-9]+$ ]] || continue
        case "$addr" in 127.*|"[::1]"*|::1*) continue ;; esac
        cs_is_protected "$p" && continue
        # 已经有同协议归属的端口不再登记 legacy
        if cs_ledger_has_proto_port "$proto" "$p"; then continue; fi
        host="${addr%:*}"
        case "$host" in
            0.0.0.0) family=v4 ;;
            "[::]"|::) family=v6 ;;
            "*"|"") family=both ;;
            *:*) family=v6 ;;
            *) family=v4 ;;
        esac
        cs_ledger_add legacy "$proto" "$p" "imported-listening" "$family" 0 "" && n=$((n+1))
    done < <( { ss -Hltn 2>/dev/null | awk '{print "tcp",$4}'; ss -Huln 2>/dev/null | awk '{print "udp",$4}'; } )
    ok "已导入当前监听端口 $n 个（owner=legacy）"
}

cs_disable_foreign() { # [--stop-foreign] [--delete-inet-filter]；默认什么都不做
    local stop=0 del=0 a ts
    for a in "$@"; do case "$a" in --stop-foreign) stop=1 ;; --delete-inet-filter) del=1 ;; esac; done
    ts=$(date +%Y%m%d-%H%M%S)
    if (( stop )); then
        # 备份 crontab 后移除 @reboot iptables-restore（第三方自恢复）
        if crontab -l 2>/dev/null | grep -qE '@reboot .*iptables-restore'; then
            crontab -l >"$CS_ROOT/crontab.bak.$ts" 2>/dev/null || true
            crontab -l 2>/dev/null | grep -vE '@reboot .*iptables-restore' | crontab - 2>/dev/null || true
            info "已移除 @reboot iptables-restore（原 crontab 见 $CS_ROOT/crontab.bak.$ts）"
        fi
        for u in nftables nftables-ufw-panel sb-panel-nft firewalld; do
            if systemctl list-unit-files 2>/dev/null | grep -q "^${u}.service"; then
                systemctl stop "$u" >/dev/null 2>&1 || true
                systemctl disable "$u" >/dev/null 2>&1 || true
                info "已停用 $u.service（显式 --stop-foreign）"
            fi
        done
        if systemctl list-unit-files 2>/dev/null | grep -q '^netfilter-persistent.service'; then
            systemctl disable netfilter-persistent >/dev/null 2>&1 || true
            info "已禁用 netfilter-persistent（规则改由 catSafety 管理）"
        fi
    fi
    if (( del )); then
        # 外来 nft inet filter 会先于我们的表 drop；只有显式 --delete-inet-filter 才删。
        if [[ "$(cs_backend_get)" == "nft" ]] && have nft \
           && nft list table inet filter >/dev/null 2>&1; then
            nft delete table inet filter 2>/dev/null && info "已移除外来 inet filter 表（显式 --delete-inet-filter，备份中可恢复）"
        fi
    fi
    (( stop || del )) || info "未指定 --stop-foreign/--delete-inet-filter：不改动外来防火墙服务/规则"
    return 0
}

cs_takeover_manifest() { # 只读输出接管前清单
    local be line proto port
    be=$(cs_backend_get)
    echo "== catSafety takeover manifest =="
    echo "backend=$be"
    echo "enabled=$(cs_enabled_get)"
    echo "foreign=$(cs_foreign_list)"
    echo "ssh_ports=$(cs_ssh_ports | paste -sd, -)"
    echo "nft_inet_filter=$([[ "$be" == nft ]] && have nft && nft list table inet filter >/dev/null 2>&1 && echo yes || echo no)"
    echo "kernel_ports: xray=$(cs_kernel_ports xray | wc -w) mihomo=$(cs_kernel_ports mihomo | wc -w) sing-box=$(cs_kernel_ports sing-box | wc -w)"
    echo "listeners:"
    { ss -Hltn 2>/dev/null | awk '{print "  tcp "$4}'; ss -Huln 2>/dev/null | awk '{print "  udp "$4}'; } | sort -u
    echo "docker_published:"
    cs_docker_published | awk -F'\t' '{printf "  %s %s:%s/%s -> %s\n",$1,$2,$3,$4,$5}'
    echo "ledger_rows=$(wc -l <"$CS_LEDGER" 2>/dev/null || echo 0)"
    echo "legacy_rows=$(awk -F'\t' '$1=="legacy"{n++} END{print n+0}' "$CS_LEDGER" 2>/dev/null || echo 0)"
    echo "planned_mutations: backup -> import existing rules -> import listening -> sync kernel -> enable backend (deadman) ; foreign services are NOT stopped unless --stop-foreign ; nft inet filter is NOT deleted unless --delete-inet-filter"
}

cs_takeover() { # [--dry-run] [--yes]
    local dry=0 yes=0 manifest=0 stop_foreign=0 delete_filter=0 no_import=0 a
    for a in "$@"; do case "$a" in
        --dry-run) dry=1 ;;
        --yes|-y) yes=1 ;;
        --manifest) manifest=1 ;;
        --stop-foreign) stop_foreign=1 ;;
        --delete-inet-filter) delete_filter=1 ;;
        --no-import) no_import=1 ;;
        *) err "未知选项: $a"; return 2 ;;
    esac; done
    local be; be=$(cs_backend_get)
    if (( manifest )); then cs_takeover_manifest; return 0; fi
    hr
    printf '  %b接管方案%b\n' "$B" "$R"
    printf '    当前后端选择 : %s\n' "$be"
    printf '    检测到外部   : %s\n' "$(cs_foreign_list)"
    printf '    SSH 端口     : %s\n' "$(cs_ssh_ports | paste -sd' ' -)"
    printf '    三内核端口   : X=%s M=%s SB=%s\n' \
        "$(cs_kernel_ports xray | wc -w)" "$(cs_kernel_ports mihomo | wc -w)" "$(cs_kernel_ports sing-box | wc -w)"
    printf '    外来服务停止 : %s  删除 inet filter : %s\n' \
        "$([[ $stop_foreign == 1 ]] && echo 是 || echo 否)" \
        "$([[ $delete_filter == 1 ]] && echo 是 || echo 否)"
    hr
    if (( dry )); then
        info "预演：以下动作不会执行"
        cs_kernel_sync --dry-run
        info "将备份 /etc/ufw /etc/nftables* /etc/iptables /etc/fail2ban + crontab + 当前规则"
        if (( no_import )); then info "将跳过导入现有规则/监听"; else
            info "将导入现有 ACCEPT 规则与当前监听为 owner=legacy（按实际 proto/family）"; fi
        if (( stop_foreign )); then info "将停用第三方防火墙服务（显式 --stop-foreign）"; else
            info "不会停用第三方防火墙服务（需 --stop-foreign）"; fi
        if (( delete_filter )); then info "将删除外来 nft inet filter（显式 --delete-inet-filter）"; else
            info "不会删除外来 nft inet filter（需 --delete-inet-filter）"; fi
        info "将用后端 $be 启用策略（带 180s deadman + SSH 校验）"
        echo
        cs_takeover_manifest
        return 0
    fi
    # 未显式允许前，不处理会让 SSH 规则失效的外来 inet filter
    if [[ "$be" == "nft" ]] && have nft && nft list table inet filter >/dev/null 2>&1 \
       && (( ! delete_filter )); then
        err "检测到外来 nft table inet filter。为不误删/不破坏可达性，接管已中止。"
        err "如确认接管，请显式加 --delete-inet-filter（会先备份）或先人工处理该表。"
        return 1
    fi
    if (( ! yes )); then
        warn "接管会：导入 legacy 规则 + 启用 $be 的默认拒绝策略。"
        (( stop_foreign )) && warn "已指定 --stop-foreign：将停用第三方防火墙服务。"
        (( delete_filter )) && warn "已指定 --delete-inet-filter：将删除外来 nft inet filter 表。"
        confirm_ "确认接管? (y/N)" || { info "已取消"; return 0; }
    fi
    local bak; bak=$(cs_backup) || { err "备份失败，拒绝接管"; return 1; }
    ok "已备份: $bak"

    if (( ! no_import )); then
        cs_import_existing
        cs_import_listening
    fi
    cs_kernel_sync >/dev/null 2>&1 || true
    if (( stop_foreign || delete_filter )); then
        local dargs=()
        (( stop_foreign )) && dargs+=(--stop-foreign)
        (( delete_filter )) && dargs+=(--delete-inet-filter)
        cs_disable_foreign "${dargs[@]}"
    fi
    cs_backend_set "$be" || { err "后端设置失败"; return 1; }
    cs_enabled_set 1
    if ! cs_enable; then
        err "启用失败 —— 已回滚到 panic 状态"
        cs_panic >/dev/null 2>&1
        err "备份在 $bak，可执行: catSafety restore $bak"
        return 1
    fi
    cs_install_guard >/dev/null 2>&1 || true
    cs_install_restore_unit >/dev/null 2>&1 || true
    ok "接管完成。当前后端: $be；SSH: $(cs_ssh_ports | paste -sd, -)"
}

# ---------------------------- systemd 单元 ----------------------------
cs_install_guard() {
    [[ -d /run/systemd/system ]] || { info "非 systemd 环境，跳过 guard 单元"; return 0; }
    local bin; bin=$(command -v catSafety 2>/dev/null || echo "$CS_INSTALL_DIR/catSafety.sh")
    cat >"$CS_UNIT_DIR/catSafety-guard.service" <<EOF
[Unit]
Description=catSafety SSH guard (auto-restore firewall rules)
After=network-online.target ufw.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${bin} guard
EOF
    cat >"$CS_UNIT_DIR/catSafety-guard.timer" <<EOF
[Unit]
Description=catSafety SSH guard timer

[Timer]
OnBootSec=20
OnUnitActiveSec=60
AccuracySec=5s

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable --now catSafety-guard.timer >/dev/null 2>&1 || true
    ok "已安装 SSH 守护: catSafety-guard.timer（每分钟）"
}

cs_install_restore_unit() {
    [[ -d /run/systemd/system ]] || return 0
    local bin; bin=$(command -v catSafety 2>/dev/null || echo "$CS_INSTALL_DIR/catSafety.sh")
    cat >"$CS_UNIT_DIR/catSafety-restore.service" <<EOF
[Unit]
Description=catSafety restore firewall rules from ledger
After=network-online.target ufw.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${bin} apply
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable catSafety-restore.service >/dev/null 2>&1 || true
    ok "已安装开机恢复: catSafety-restore.service"
}

# ---------------------------- 包安装 ----------------------------
cs_pkg_install() { # <pkg...>
    local p
    if have apt-get; then
        DEBIAN_FRONTEND=noninteractive apt-get install -y "$@" >/dev/null 2>&1
    elif have dnf; then dnf install -y "$@" >/dev/null 2>&1
    elif have yum; then yum install -y "$@" >/dev/null 2>&1
    elif have apk; then apk add "$@" >/dev/null 2>&1
    else
        err "没有可用的包管理器"; return 1
    fi
}

# ---------------------------- Fail2ban ----------------------------
cs_f2b_banaction() {
    case "$(cs_backend_get)" in
        ufw)       echo ufw ;;
        nft)       echo nftables-multiport ;;
        iptables)  echo iptables-multiport ;;
        firewalld) echo firewallcmd-multiport ;;
        *)         echo iptables-multiport ;;
    esac
}

cs_f2b_install() {
    have fail2ban-client || { info "安装 fail2ban..."; cs_pkg_install fail2ban || { err "安装失败（检查网络/源）"; return 1; }; }
    local jail=/etc/fail2ban/jail.d/zzz-catSafety.local
    local admin_ip="" ports ban
    ports=$(cs_ssh_ports | paste -sd, -)
    ban=$(cs_f2b_banaction)
    # 当前登录的管理 IP 自动加白，避免自己被 ban
    if [[ -n "${SSH_CLIENT:-}" ]]; then
        admin_ip="${SSH_CLIENT%% *}"
    elif [[ -n "${SSH_CONNECTION:-}" ]]; then
        admin_ip="${SSH_CONNECTION%% *}"
    fi
    mkdir -p /etc/fail2ban/jail.d
    local bak=""
    if [[ -f "$jail" ]]; then
        bak="$jail.bak.$(date +%Y%m%d-%H%M%S)"; cp -f "$jail" "$bak" 2>/dev/null || true
    fi
    {
        echo "[DEFAULT]"
        echo "banaction = ${ban}"
        echo "ignoreip = 127.0.0.1/8 ::1${admin_ip:+ ${admin_ip}}"
        echo "bantime = 1h"
        echo "findtime = 10m"
        echo "maxretry = 5"
        echo ""
        echo "[sshd]"
        echo "enabled = true"
        echo "port = ${ports}"
        echo "backend = systemd"
    } >"$jail"
    ok "已写入 $jail（banaction=$ban, 白名单=${admin_ip:-无}）"
    # 先做配置语法检查，过了再重启；失败自动恢复旧文件
    if ! fail2ban-client -t >/dev/null 2>&1; then
        err "fail2ban 配置检查失败"
        fail2ban-client -t 2>&1 | tail -8
        if [[ -n "$bak" ]]; then cp -f "$bak" "$jail" 2>/dev/null; warn "已恢复旧配置: $bak"; fi
        return 1
    fi
    systemctl enable fail2ban >/dev/null 2>&1 || true
    systemctl restart fail2ban >/dev/null 2>&1 || { err "fail2ban 启动失败"; systemctl status fail2ban --no-pager 2>&1 | tail -5; return 1; }
    sleep 1
    cs_f2b_status
}

cs_f2b_status() {
    if ! have fail2ban-client; then
        cs_box_top "Fail2ban"
        cs_box_row "  未安装（菜单 1 可安装）"
        cs_box_bot
        return 0
    fi
    local j
    cs_box_top "Fail2ban"
    cs_box_kv "服务" "$(systemctl is-active --quiet fail2ban 2>/dev/null && echo "${GRN}运行中${R}" || echo "${RED}未运行${R}")"
    cs_box_kv "banaction" "$(grep -hE '^banaction' /etc/fail2ban/jail.d/*.local /etc/fail2ban/jail.local 2>/dev/null | tail -1 | sed 's/.*= *//')"
    cs_box_kv "白名单" "$(grep -hE '^ignoreip' /etc/fail2ban/jail.d/*.local /etc/fail2ban/jail.local 2>/dev/null | tail -1 | sed 's/.*= *//')"
    cs_box_sep
    for j in $(fail2ban-client status 2>/dev/null | sed -n 's/.*Jail list:[[:space:]]*//p' | tr ',' ' '); do
        cs_box_row "$(printf '  %-12s %s 个封禁' "$j" "$(fail2ban-client status "$j" 2>/dev/null | sed -n 's/.*Currently banned:[[:space:]]*//p')")"
        fail2ban-client status "$j" 2>/dev/null | sed -n 's/.*Banned IP list:[[:space:]]*/      /p' | sed 's/^/ /' | while IFS= read -r l; do
            cs_box_row "${DIM}${l}${R}"
        done
    done
    cs_box_bot
}

# 检查"当前登录 IP 是否被自己的 fail2ban 封了"—— 这是 SSH 失联的常见原因之一
cs_f2b_check() {
    have fail2ban-client || { info "fail2ban 未安装"; return 0; }
    local ip="" j bad=0
    [[ -n "${SSH_CLIENT:-}" ]] && ip="${SSH_CLIENT%% *}"
    [[ -z "$ip" && -n "${SSH_CONNECTION:-}" ]] && ip="${SSH_CONNECTION%% *}"
    for j in $(fail2ban-client status 2>/dev/null | sed -n 's/.*Jail list:[[:space:]]*//p' | tr ',' ' '); do
        if fail2ban-client status "$j" 2>/dev/null | grep -E 'Banned IP list:' | grep -qF "$ip"; then
            warn "当前 IP $ip 被 jail $j 封禁 → 自动解封"
            fail2ban-client set "$j" unbanip "$ip" >/dev/null 2>&1 && bad=1
        fi
    done
    (( bad )) && ok "已解封当前 IP" || ok "当前 IP 未被封"
    return 0
}

cs_f2b_unban() { # <ip|all>
    have fail2ban-client || { err "fail2ban 未安装"; return 1; }
    if [[ "${1:-}" == "all" || -z "${1:-}" ]]; then
        fail2ban-client unban --all >/dev/null 2>&1
        ok "已解封全部 IP"
    else
        fail2ban-client unban "$1" >/dev/null 2>&1 && ok "已解封 $1" || err "解封失败: $1"
    fi
}

cs_f2b_whitelist() { # <ip>
    local ip="${1:-}" jail=/etc/fail2ban/jail.d/zzz-catSafety.local
    [[ "$ip" =~ ^[0-9a-fA-F:.]+$ ]] || { err "IP 格式不对"; return 1; }
    [[ -f "$jail" ]] || { err "先安装 fail2ban"; return 1; }
    if grep -q "ignoreip =.*\b${ip}\b" "$jail"; then info "$ip 已在白名单"; return 0; fi
    sed -i "s|^ignoreip = \(.*\)$|ignoreip = \1 ${ip}|" "$jail" 2>/dev/null || echo "ignoreip = ${ip}" >>"$jail"
    systemctl restart fail2ban >/dev/null 2>&1 || true
    ok "已加入白名单: $ip"
}

# ---------------------------- 列表 / 对账 ----------------------------
cs_ports_list() {
    cs_box_top "端口账本"
    cs_box_row "$(printf '%b%s%b' "$DIM" "$(cs_pad "OWNER" 10) $(cs_pad "PROTO" 6) $(cs_pad "PORT/RANGE" 14) $(cs_pad "FAMILY" 6) $(cs_pad "状态" 16) 标签" "$R")"
    cs_box_sep
    if [[ -s "$CS_LEDGER" ]]; then
        local owner proto port tag ts family lease range st line pdisp
        while IFS=$'\t' read -r owner proto port tag ts family lease range; do
            [[ -n "$port" ]] || continue
            family="${family:-both}"; range="${range:-}"
            st=""
            cs_rule_ok_for "$proto" "$port" "$family" "$range" && st+="${GRN}规则✓${R} " || st+="${RED}规则✗${R} "
            cs_listen_has tcp "$port" || cs_listen_has udp "$port" && st+="${GRN}监听✓${R}" || st+="${DIM}监听✗${R}"
            pdisp="${range:-$port}"
            line="$(cs_pad "$owner" 10) $(cs_pad "$proto" 6) $(cs_pad "$pdisp" 14) $(cs_pad "$family" 6) "
            cs_box_row "${line}${st}  ${DIM}${tag}${R}"
        done <"$CS_LEDGER"
    else
        cs_box_row "${DIM}（账本为空）${R}"
    fi
    cs_box_bot
}

cs_drift_check() {
    local drift=0 p be; be=$(cs_backend_get)
    echo "后端: $be  启用: $(cs_enabled_get)"
    # SSH
    while read -r p; do
        [[ -n "$p" ]] || continue
        cs_rule_exists tcp "$p" || { echo "DRIFT: SSH $p 未放行"; drift=1; }
    done < <(cs_ssh_ports)
    # 账本规则
    if [[ -s "$CS_LEDGER" ]]; then
        while IFS=$'\t' read -r owner proto port tag ts family lease range; do
            [[ "$port" =~ ^[0-9]+$ ]] || continue
            family="${family:-both}"; range="${range:-}"
            cs_rule_ok_for "$proto" "$port" "$family" "$range" || { echo "DRIFT: $owner $proto/${range:-$port} family=$family 账本有、规则无"; drift=1; }
        done <"$CS_LEDGER"
    fi
    # 监听但没账本（只报内核端口）
    local owner proto p
    for owner in xray mihomo sing-box; do
        while read -r proto p; do
            [[ -n "$proto" && -n "$p" ]] || continue
            cs_is_protected "$p" && continue
            if [[ "$proto" == "both" ]]; then
                cs_ledger_has "$owner" both "$p" || { cs_ledger_has "$owner" tcp "$p" && cs_ledger_has "$owner" udp "$p"; } || {
                    cs_ledger_has_port "$p" || { echo "DRIFT: $owner 端口 $p 在配置里，但账本没有"; drift=1; }
                }
            elif ! cs_ledger_has "$owner" "$proto" "$p" && ! cs_ledger_has "$owner" both "$p" && ! cs_ledger_has_port "$p"; then
                echo "DRIFT: $owner $proto/$p 在配置里，但账本没有"
                drift=1
            fi
        done < <(cs_kernel_entries "$owner")
    done
    (( drift == 0 )) && echo "OK: 无漂移"
    return $drift
}

# ---------------------------- 状态 / 自检 ----------------------------
cs_age_str() { # <ts> → "12s 前"
    local ts="${1:-0}" now age
    now=$(date +%s)
    [[ "$ts" =~ ^[0-9]+$ ]] || { printf '未知'; return; }
    age=$((now - ts))
    (( age < 0 )) && age=0
    if (( age < 60 )); then printf '%ss 前' "$age"
    elif (( age < 3600 )); then printf '%smin 前' "$((age/60))"
    elif (( age < 86400 )); then printf '%sh 前' "$((age/3600))"
    else printf '%sd 前' "$((age/86400))"; fi
}

cs_guard_age() { cs_age_str "$(cat "$CS_ROOT/guard.last" 2>/dev/null || echo 0)"; }
cs_scan_age()  { cs_age_str "$(cat "$CS_LAST_SCAN_FILE" 2>/dev/null || echo 0)"; }

cs_f2b_summary() {
    if systemctl is-active --quiet fail2ban 2>/dev/null; then
        local j; j=$(fail2ban-client status 2>/dev/null | sed -n 's/.*Jail list:[[:space:]]*//p' | tr -d ' ')
        printf '运行中%s' "${j:+ · ${j//,/ · }}"
    else
        printf '未运行'
    fi
}

cs_unit_state() { # <unit> → active/inactive/未安装（单行）
    if systemctl list-unit-files 2>/dev/null | grep -q "^${1}"; then
        local st; st=$(systemctl is-active "$1" 2>/dev/null)
        printf '%s' "${st:-inactive}"
    else
        printf '未安装'
    fi
}

cs_status() {
    local be enabled active ssh guard f2b
    be=$(cs_backend_get); enabled=$(cs_enabled_get); active=$(cs_backend_active && echo 是 || echo 否)
    ssh=$(cs_ssh_ports | paste -sd, -)
    guard=$(systemctl is-active catSafety-guard.timer 2>/dev/null || echo 未安装)
    f2b=$(cs_f2b_summary)
    cs_box_top "catSafety 状态"
    cs_box_kv "版本" "v${CS_VERSION}"
    cs_box_kv "后端" "${B}${be}${R}"
    cs_box_kv "启用" "$([[ "$enabled" == "1" ]] && echo "${GRN}是${R}" || echo "${YEL}否${R}")  · 实际生效: ${active}"
    cs_box_sep
    cs_box_kv "SSH 端口" "${B}${ssh}${R}  · 规则: $(cs_ssh_verify && echo "${GRN}完整${R}" || echo "${RED}缺失:$(cs_ssh_rule_missing)${R}")"
    cs_box_kv "SSH 守护" "$([[ "$guard" == "active" ]] && echo "${GRN}运行中${R} · $(cs_guard_age)检查" || echo "${YEL}${guard}${R}")"
    cs_box_kv "自动开放" "扫描 $(cs_autoscan_mode) · 回收 $(cs_autoclose_on && echo 开 || echo 关) · 最近 $(cs_scan_age)"
    cs_box_kv "Fail2ban" "${f2b}"
    cs_box_sep
    cs_box_kv "账本" "$([[ -f "$CS_LEDGER" ]] && wc -l <"$CS_LEDGER" || echo 0) 条 · owner 清单 $([[ -d "$CS_OWNERS_DIR" ]] && ls -1 "$CS_OWNERS_DIR"/*.ports 2>/dev/null | wc -l || echo 0) 个"
    cs_box_kv "内核端口" "X=$(cs_kernel_ports xray | wc -w) · M=$(cs_kernel_ports mihomo | wc -w) · SB=$(cs_kernel_ports sing-box | wc -w)"
    cs_box_kv "外部防火墙" "$(cs_foreign_list)"
    cs_box_bot
}

cs_selfcheck() {
    local fail=0
    echo "== catSafety 自检"
    bash -n "${BASH_SOURCE[0]:-$0}" && echo "  OK bash 语法" || { echo "  FAIL 语法"; fail=1; }
    local p; p=$(cs_ssh_ports)
    [[ -n "$p" ]] && echo "  OK SSH 端口: $(echo "$p" | paste -sd' ' -)" || { echo "  FAIL 检测不到 SSH 端口"; fail=1; }
    if [[ "$(cs_enabled_get)" == "1" ]]; then
        cs_ssh_verify && echo "  OK 所有 SSH 端口已放行" || { echo "  FAIL SSH 规则缺失"; fail=1; }
        cs_backend_active && echo "  OK 后端生效" || { echo "  FAIL 后端未生效"; fail=1; }
    fi
    [[ -f "$CS_LEDGER" ]] && echo "  OK 账本 $(wc -l <"$CS_LEDGER") 条" || echo "  -- 账本为空"
    echo "== 结果: $([[ $fail -eq 0 ]] && echo PASS || echo FAIL)"
    return $fail
}

# ---------------------------- 菜单 ----------------------------
cs_menu_header() {
    clear 2>/dev/null || true
    local be en ssh_ports guard_txt fw_txt auto_txt f2b_txt
    be=$(cs_backend_get)
    en=$(cs_enabled_get)
    ssh_ports=$(cs_ssh_ports | paste -sd, -)

    if systemctl is-active --quiet catSafety-guard.timer 2>/dev/null; then
        guard_txt="${GRN}运行中${R} · 端口 ${B}${ssh_ports}${R} · $(cs_guard_age)检查"
    else
        guard_txt="${YEL}未运行${R} · 端口 ${B}${ssh_ports}${R}"
    fi
    if [[ "$en" == "1" ]]; then
        fw_txt="${GRN}已启用${R} · 后端 ${B}${be}${R} · 账本 $([[ -f "$CS_LEDGER" ]] && wc -l <"$CS_LEDGER" || echo 0) 条"
    else
        fw_txt="${YEL}未启用${R} · 后端 ${B}${be}${R}"
    fi
    auto_txt="扫描 $(cs_autoscan_mode) · 回收 $(cs_autoclose_on && echo "${GRN}开${R}" || echo "${YEL}关${R}") · 最近 $(cs_scan_age)"
    if systemctl is-active --quiet fail2ban 2>/dev/null; then
        f2b_txt="${GRN}运行中${R} · $(cs_f2b_summary | sed 's/^运行中 · //')"
    else
        f2b_txt="${YEL}未运行${R}"
    fi

    cs_banner
    cs_box_top "运行状态"
    cs_box_kv "SSH 守护" "$guard_txt"
    cs_box_kv "防火墙" "$fw_txt"
    cs_box_kv "自动开放" "$auto_txt"
    cs_box_kv "Fail2ban" "$f2b_txt"
    cs_box_bot
}



cs_menu_ufw() {
    while true; do
        cs_menu_header
        cs_box_top "UFW"
        cs_box_kv "安装" "$(have ufw && echo 是 || echo 否)"
        cs_box_kv "状态" "$(have ufw && (ufw status 2>/dev/null | head -1) || echo 未安装)"
        cs_box_kv "当前后端" "$(cs_backend_get)"
        cs_box_sep
        cs_box_menu "1" "安装 UFW" "apt install ufw"
        cs_box_menu "2" "启用 UFW" "安全模式，带 180s 回滚"
        cs_box_menu "3" "停用 UFW" "保留规则"
        cs_box_menu "4" "查看状态" "ufw status verbose"
        cs_box_menu "5" "设为后端" "catSafety 后续按 ufw 管"
        cs_box_sep
        cs_box_menu "0" "返回" "" "$RED"
        cs_box_bot
        printf '  %b请选择 [0-5]: %b' "$GRN" "$R"
        read -r c || return 0
        case "$c" in
            1) cs_pkg_install ufw && ok "UFW 已安装" || err "安装失败"; pause_ ;;
            2) cs_backend_set ufw; cs_enable; pause_ ;;
            3) ufw disable >/dev/null 2>&1; cs_enabled_set 0; ok "UFW 已停用"; pause_ ;;
            4) ufw status verbose 2>/dev/null | sed 's/^/  /'; pause_ ;;
            5) cs_backend_set ufw; ok "后端已设为 ufw"; pause_ ;;
            0) return 0 ;;
            *) err "无效选项"; pause_ ;;
        esac
    done
}

cs_menu_nft() {
    while true; do
        cs_menu_header
        cs_box_top "nftables"
        cs_box_kv "安装" "$(have nft && echo 是 || echo 否)"
        cs_box_kv "自有表" "$(nft list table inet "$CS_NFT_TABLE" >/dev/null 2>&1 && echo 存在 || echo 无)"
        cs_box_kv "当前后端" "$(cs_backend_get)"
        cs_box_sep
        cs_box_menu "1" "安装 nftables" "apt install nftables"
        cs_box_menu "2" "启用 nftables" "自有表 + 默认拒绝"
        cs_box_menu "3" "停用" "删除自有表"
        cs_box_menu "4" "查看规则" "nft list table"
        cs_box_menu "5" "设为后端" "catSafety 后续按 nft 管"
        cs_box_sep
        cs_box_menu "0" "返回" "" "$RED"
        cs_box_bot
        printf '  %b请选择 [0-5]: %b' "$GRN" "$R"
        read -r c || return 0
        case "$c" in
            1) cs_pkg_install nftables && ok "nftables 已安装" || err "安装失败"; pause_ ;;
            2) cs_backend_set nft; cs_enable; pause_ ;;
            3) cs_nft_delete; cs_enabled_set 0; ok "自有表已删除"; pause_ ;;
            4) nft list table inet "$CS_NFT_TABLE" 2>/dev/null | sed 's/^/  /' || info "表不存在"; pause_ ;;
            5) cs_backend_set nft; ok "后端已设为 nft"; pause_ ;;
            0) return 0 ;;
            *) err "无效选项"; pause_ ;;
        esac
    done
}

cs_menu_f2b() {
    while true; do
        cs_menu_header
        cs_f2b_status
        cs_box_top "Fail2ban 操作"
        cs_box_menu "1" "安装 / 重配" "写 zzz-catSafety.local，失败自动回滚"
        cs_box_menu "2" "解封全部" "清空所有 jail 的封禁"
        cs_box_menu "3" "解封单个 IP" ""
        cs_box_menu "4" "加白名单" "ignoreip，重启生效"
        cs_box_menu "5" "重启服务" ""
        cs_box_menu "6" "检查当前 IP" "被自己的 jail 封了就解封"
        cs_box_sep
        cs_box_menu "0" "返回" "" "$RED"
        cs_box_bot
        printf '  %b请选择 [0-6]: %b' "$GRN" "$R"
        read -r c || return 0
        case "$c" in
            1) cs_f2b_install; pause_ ;;
            2) cs_f2b_unban all; pause_ ;;
            3) printf '  IP: '; read -r ip; cs_f2b_unban "$ip"; pause_ ;;
            4) printf '  IP: '; read -r ip; cs_f2b_whitelist "$ip"; pause_ ;;
            5) systemctl restart fail2ban >/dev/null 2>&1 && ok "已重启" || err "重启失败"; pause_ ;;
            6) cs_f2b_check; pause_ ;;
            0) return 0 ;;
            *) err "无效选项"; pause_ ;;
        esac
    done
}

cs_menu_ssh() {
    while true; do
        cs_menu_header
        cs_ssh_status
        cs_box_top "SSH 保护操作"
        cs_box_menu "1" "立即补齐 SSH 放行" "把缺的规则补上"
        cs_box_menu "2" "安装/启动守护" "每分钟自检并抢救"
        cs_box_menu "3" "停止守护" "不推荐，除非你在调试"
        cs_box_menu "4" "PANIC 紧急放行" "停用防火墙保证能进" "$RED"
        cs_box_sep
        cs_box_menu "0" "返回" "" "$RED"
        cs_box_bot
        printf '  %b请选择 [0-4]: %b' "$GRN" "$R"
        read -r c || return 0
        case "$c" in
            1) cs_ssh_protect; pause_ ;;
            2) cs_install_guard; pause_ ;;
            3) systemctl disable --now catSafety-guard.timer >/dev/null 2>&1; ok "守护已停止"; pause_ ;;
            4) confirm_ "确认 PANIC（会停用防火墙）? (y/N)" && cs_panic; pause_ ;;
            0) return 0 ;;
            *) err "无效选项"; pause_ ;;
        esac
    done
}

cs_menu_ports() {
    while true; do
        cs_menu_header
        cs_ports_list
        cs_box_top "端口操作"
        cs_box_menu "1" "放行端口" "立即写入账本与后端"
        cs_box_menu "2" "关闭端口" "只关账本里归属明确的"
        cs_box_menu "3" "三内核同步" "按配置扫描并放行"
        cs_box_menu "4" "漂移检查" "账本/规则/监听三方对账"
        cs_box_menu "5" "自动对账" "按监听状态开关"
        cs_box_sep
        cs_box_menu "0" "返回" "" "$RED"
        cs_box_bot
        printf '  %b请选择 [0-5]: %b' "$GRN" "$R"
        read -r c || return 0
        case "$c" in
            1)
                printf '  owner (xray/mihomo/sing-box/share/自定义): '; read -r o
                printf '  端口[/proto] (如 12345 或 12345/udp): '; read -r sp
                local pp; pp=$(cs_norm_port "$sp") || { err "端口格式不对"; pause_; continue; }
                cs_open "${o:-custom}" "${pp#* }" "${pp%% *}" "manual" && ok "已放行 $sp" || err "放行失败"
                pause_ ;;
            2)
                printf '  owner: '; read -r o
                printf '  端口[/proto]: '; read -r sp
                local pp; pp=$(cs_norm_port "$sp") || { err "端口格式不对"; pause_; continue; }
                cs_close "${o:-custom}" "${pp#* }" "${pp%% *}" && ok "已关闭 $sp" || err "关闭失败"
                pause_ ;;
            3) cs_kernel_sync; pause_ ;;
            4) cs_drift_check; pause_ ;;
            5) cs_autosync; pause_ ;;
            0) return 0 ;;
            *) err "无效选项"; pause_ ;;
        esac
    done
}

cs_menu_auto() {
    while true; do
        cs_menu_header
        cs_box_top "自动开放"
        cs_box_kv "自动扫描" "$(cs_autoscan_mode)"
        cs_box_kv "自动回收" "$(cs_autoclose_on && echo "${GRN}开${R}" || echo 关)"
        cs_box_kv "宽限期" "${CS_AUTO_GRACE} 秒"
        cs_box_kv "最近扫描" "$(cs_scan_age)"
        cs_box_sep
        cs_box_menu "1" "切换扫描模式" "off → report（只报告）→ allow（仅显式 allowlist）"
        cs_box_menu "2" "开/关 自动回收" "监听消失后是否自动关闭"
        cs_box_menu "3" "立即对账" "马上执行一次"
        cs_box_sep
        cs_box_menu "0" "返回" "" "$RED"
        cs_box_bot
        printf '  %b请选择 [0-3]: %b' "$GRN" "$R"
        read -r c || return 0
        case "$c" in
            1) case "$(cs_autoscan_mode)" in
                   off)    cs_autoscan_set report; ok "自动扫描=report（只报告，不自动放行）" ;;
                   report) cs_autoscan_set allow;  ok "自动扫描=allow（仅显式 allowlist 放行）" ;;
                   *)      cs_autoscan_set off;    warn "自动扫描已关闭" ;;
               esac; pause_ ;;
            2) cs_autoclose_on && { cs_autoclose_set 0; warn "自动回收已关（只开不关）"; } || { cs_autoclose_set 1; ok "自动回收已开"; }; pause_ ;;
            3) cs_autosync; pause_ ;;
            0) return 0 ;;
            *) err "无效选项"; pause_ ;;
        esac
    done
}

cs_menu_backup() {
    while true; do
        cs_menu_header
        local last; last=$(ls -1 "$CS_BACKUP" 2>/dev/null | tail -1)
        cs_box_top "备份 / 恢复"
        cs_box_kv "备份目录" "$CS_BACKUP"
        cs_box_kv "最近备份" "${last:-无}"
        cs_box_sep
        cs_box_menu "1" "立即备份" "iptables/nft/ufw/crontab//etc"
        cs_box_menu "2" "从备份恢复" "输入目录名"
        cs_box_menu "3" "查看备份列表" ""
        cs_box_sep
        cs_box_menu "0" "返回" "" "$RED"
        cs_box_bot
        printf '  %b请选择 [0-3]: %b' "$GRN" "$R"
        read -r c || return 0
        case "$c" in
            1) d=$(cs_backup) && ok "已备份到 $d"; pause_ ;;
            2) printf '  备份目录名: '; read -r d; cs_restore "$CS_BACKUP/$d"; pause_ ;;
            3) ls -1 "$CS_BACKUP" 2>/dev/null | sed 's/^/  /'; pause_ ;;
            0) return 0 ;;
            *) err "无效选项"; pause_ ;;
        esac
    done
}

cs_restore() { # <dir>
    local dir="${1:-}"
    [[ -d "$dir" ]] || { err "备份目录不存在: $dir"; return 1; }
    confirm_ "恢复会覆盖当前防火墙配置，确认? (y/N)" || return 0
    if [[ -f "$dir/etc-fw.tar.gz" ]]; then
        tar -xzf "$dir/etc-fw.tar.gz" -C / 2>/dev/null || warn "解包部分失败"
    fi
    [[ -f "$dir/ledger.tsv" ]] && cp -f "$dir/ledger.tsv" "$CS_LEDGER" 2>/dev/null || true
    if [[ -f "$dir/iptables.v4" ]] && have iptables-restore; then
        iptables-restore <"$dir/iptables.v4" 2>/dev/null || true
    fi
    if [[ -f "$dir/ip6tables.v6" ]] && have ip6tables-restore; then
        ip6tables-restore <"$dir/ip6tables.v6" 2>/dev/null || true
    fi
    systemctl daemon-reload >/dev/null 2>&1 || true
    ok "恢复完成（必要时手动重启 ufw/nftables/fail2ban）"
}

main_menu() {
    while true; do
        cs_menu_header
        cs_box_top "功能菜单"
        cs_box_menu "1" "UFW"        "安装 / 启用 / 停用 / 状态"
        cs_box_menu "2" "nftables"   "安装 / 启用 / 停用 / 规则"
        cs_box_menu "3" "Fail2ban"   "安装 / 状态 / 解封 / 白名单"
        cs_box_menu "4" "一键接管"   "导入规则 + 三内核（默认不停第三方/不删外来表）" "$MAG"
        cs_box_menu "5" "SSH 保护"   "状态 / 自动抢救 / PANIC" "$MAG"
        cs_box_menu "6" "端口管理"   "列表 / 放行 / 关闭 / 对账"
        cs_box_menu "7" "三内核同步" "立即扫描并放行当前端口"
        cs_box_menu "8" "自动开放"   "扫描 [$(cs_autoscan_mode)] · 回收 [$(cs_autoclose_on && echo 开 || echo 关)]"
        cs_box_menu "9" "备份 / 自检" "备份、恢复、自检"
        cs_box_sep
        cs_box_menu "0" "退出"       "数字选择 · 状态每分钟自动检查" "$RED"
        cs_box_bot
        printf '  %b提示: 输入数字回车；菜单会随状态自动刷新%b\n' "$DIM" "$R"
        printf '  %b请选择 [0-9]: %b' "$GRN" "$R"
        read -r c || return 0
        case "$c" in
            1) cs_menu_ufw ;;
            2) cs_menu_nft ;;
            3) cs_menu_f2b ;;
            4) cs_takeover; pause_ ;;
            5) cs_menu_ssh ;;
            6) cs_menu_ports ;;
            7) cs_kernel_sync; pause_ ;;
            8) cs_menu_auto ;;
            9) cs_menu_backup ;;
            0) return 0 ;;
            *) err "无效选项"; sleep 1 ;;
        esac
    done
}

# ---------------------------- CLI ----------------------------
cs_ledger_migrate() {
    cs_lock || { err "操作锁被占用"; return 1; }
    if [[ ! -f "$CS_LEDGER" ]]; then info "账本不存在，无需迁移"; cs_unlock; return 0; fi
    mkdir -p "$CS_ROOT" 2>/dev/null || true
    local bak="$CS_ROOT/ledger.tsv.bak.$(date +%Y%m%d-%H%M%S)" tmp
    cp -f "$CS_LEDGER" "$bak" 2>/dev/null || true
    tmp=$(mktemp) || { cs_unlock; return 1; }
    local owner proto port tag ts family lease range
    while IFS=$'\t' read -r owner proto port tag ts family lease range; do
        [[ -n "$owner" ]] || continue
        family="${family:-both}"; lease="${lease:-0}"; range="${range:-}"
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$owner" "$proto" "$port" "$tag" "$ts" "$family" "$lease" "$range"
    done <"$CS_LEDGER" >"$tmp"
    mv -f "$tmp" "$CS_LEDGER" || { rm -f "$tmp"; cs_unlock; return 1; }
    chmod 600 "$CS_LEDGER" 2>/dev/null || true
    cs_unlock
    ok "账本已迁移为 v2 8 列格式（旧行缺省 family=both, lease=0, range 为空；备份 $bak）"
}

cs_idem_payload() { # action owner proto port range family lease tag
    printf '%s|%s|%s|%s|%s|%s|%s|%s' "$1" "$2" "$3" "$4" "${5:-}" "${6:-}" "${7:-0}" "${8:-}"
}
cs_idem_check() { # <token> <payload> → 输出 new|replay|conflict
    local f="$CS_TOKEN_DIR/$1"
    if [[ ! -f "$f" ]]; then echo new; return 0; fi
    if [[ "$(cat "$f" 2>/dev/null)" == "$2" ]]; then echo replay; else echo conflict; fi
}
cs_idem_save() { # <token> <payload>
    mkdir -p "$CS_TOKEN_DIR" 2>/dev/null || return 1
    printf '%s' "$2" >"$CS_TOKEN_DIR/$1" || return 1
    chmod 600 "$CS_TOKEN_DIR/$1" 2>/dev/null || true
}

cs_port_json() { # action ok owner proto port range family lease tag replayed
    CS_PJ_ACTION="$1" CS_PJ_OK="$2" CS_PJ_OWNER="$3" CS_PJ_PROTO="$4" \
    CS_PJ_PORT="$5" CS_PJ_RANGE="$6" CS_PJ_FAMILY="$7" CS_PJ_LEASE="$8" \
    CS_PJ_TAG="$9" CS_PJ_REPLAYED="${10:-0}" python3 -c '
import json, os
def g(k, d=""):
    return os.environ.get(k, d)
port = g("CS_PJ_PORT")
rng = g("CS_PJ_RANGE")
lease = g("CS_PJ_LEASE", "0")
print(json.dumps({
    "schema": 2,
    "ok": g("CS_PJ_OK") == "1",
    "action": g("CS_PJ_ACTION"),
    "owner": g("CS_PJ_OWNER"),
    "proto": g("CS_PJ_PROTO"),
    "port": int(port) if port.isdigit() else port,
    "range": rng or None,
    "family": g("CS_PJ_FAMILY"),
    "lease": int(lease) if lease.isdigit() else 0,
    "tag": g("CS_PJ_TAG"),
    "replayed": g("CS_PJ_REPLAYED") == "1",
}, separators=(",", ":")))
'
}

cs_port_cmd() { # <open|close> <default-tag> <args...>；支持 --family/--proto/--tag/--lease/--range/--token/--json
    local action="${1:?}" default_tag="${2:-api}"; shift 2
    local owner="" spec="" proto_opt="" family="" tag="$default_tag" lease=0 range_opt="" token="" json=0
    while (( $# )); do
        case "$1" in
            --family) family="${2:-}"; shift 2 ;;
            --proto|--protocol) proto_opt="${2:-}"; shift 2 ;;
            --tag) tag="${2:-}"; shift 2 ;;
            --lease) lease="${2:-}"; shift 2 ;;
            --range) range_opt="${2:-}"; shift 2 ;;
            --token|--idempotency-token) token="${2:-}"; shift 2 ;;
            --json) json=1; shift ;;
            --) shift ;;
            -*) err "未知选项: $1"; return 2 ;;
            *)
                if [[ -z "$owner" ]]; then owner="$1"
                elif [[ -z "$spec" ]]; then spec="$1"
                else err "多余参数: $1"; return 2; fi
                shift ;;
        esac
    done
    [[ -n "$owner" && -n "$spec" ]] || { err "用法: port $action <owner> <port[-end][/proto]|proto:port> [--family v4|v6|both] [--lease 秒] [--tag 标签] [--token 幂等token] [--json]"; return 2; }
    cs_owner_name_ok "$owner" || { err "owner 名非法: $owner"; return 2; }
    cs_owner_reserved "$owner" && { err "owner 名保留: $owner"; return 2; }
    case "$family" in 4) family=v4 ;; 6) family=v6 ;; esac
    [[ -z "$family" ]] || cs_family_ok "$family" || { err "family 只能是 v4|v6|both: $family"; return 2; }
    local start proto_spec rng
    read -r start proto_spec rng < <(cs_parse_port_spec "$spec") || { err "端口/协议格式不对: $spec"; return 2; }
    if [[ -n "$proto_opt" ]]; then
        cs_proto_ok "$proto_opt" || { err "协议只能是 tcp|udp|both: $proto_opt"; return 2; }
        case "$spec" in
            */*|tcp:*|udp:*|both:*)
                [[ "$proto_spec" == "$proto_opt" ]] || { err "spec 协议与 --proto 冲突: $spec vs $proto_opt"; return 2; } ;;
        esac
        proto_spec="$proto_opt"
    fi
    if [[ -n "$range_opt" ]]; then
        local ra rb
        read -r ra rb < <(cs_parse_range "$range_opt") || { err "range 非法: $range_opt"; return 2; }
        [[ "$ra" == "$start" ]] || { err "range 必须从端口 $start 开始: $range_opt"; return 2; }
        if [[ -n "$rng" && "$rng" != "$ra-$rb" && "$rng" != "$range_opt" ]]; then
            err "spec 范围与 --range 冲突"; return 2
        fi
        if (( ra == rb )); then rng=""; else rng="${ra}-${rb}"; fi
    fi
    if [[ "$action" == "open" ]]; then
        [[ -n "$family" ]] || family=both
    else
        [[ -z "$family" ]] || :  # close 未给 family 时匹配全部族
    fi
    if [[ -n "$token" ]]; then
        [[ "$token" =~ ^[A-Za-z0-9._-]{1,64}$ ]] || { err "token 非法（字母数字._-，最多 64）: $token"; return 2; }
    fi
    local payload="" state=""
    if [[ -n "$token" ]]; then payload=$(cs_idem_payload "$action" "$owner" "$proto_spec" "$start" "$rng" "${family:-any}" "$lease" "$tag"); fi
    cs_lock || { err "操作锁被占用（$CS_LOCK_FILE），稍后重试"; return 1; }
    if [[ -n "$token" ]]; then
        state=$(cs_idem_check "$token" "$payload")
        if [[ "$state" == "replay" ]]; then
            cs_unlock
            if (( json )); then cs_port_json "$action" 1 "$owner" "$proto_spec" "$start" "$rng" "${family:-any}" "$lease" "$tag" 1; else
                ok "幂等重放: $action $owner $proto_spec/$start${rng:+ range=$rng}"
            fi
            return 0
        elif [[ "$state" == "conflict" ]]; then
            cs_unlock; err "幂等 token 已用于不同请求: $token"; return 1
        fi
    fi
    local rc=0
    if [[ "$action" == "open" ]]; then
        cs_open "$owner" "$proto_spec" "$start" "$tag" "$family" "$lease" "$rng" || rc=$?
    elif [[ "$action" == "close" ]]; then
        cs_close "$owner" "$proto_spec" "$start" "${family:-}" "$rng" || rc=$?
    else
        err "未知 port action: $action"; cs_unlock; return 2
    fi
    if (( rc == 0 )) && [[ -n "$token" ]]; then cs_idem_save "$token" "$payload" || true; fi
    cs_unlock
    if (( rc == 0 )); then
        if (( json )); then cs_port_json "$action" 1 "$owner" "$proto_spec" "$start" "$rng" "${family:-any}" "$lease" "$tag" 0
        else
            if [[ "$action" == open ]]; then ok "已放行 $owner $proto_spec/$start${rng:+ range=$rng} family=$family"
            else ok "已关闭 $owner $proto_spec/$start${rng:+ range=$rng}"; fi
        fi
    else
        if (( json )); then cs_port_json "$action" 0 "$owner" "$proto_spec" "$start" "$rng" "${family:-any}" "$lease" "$tag" 0; fi
    fi
    return "$rc"
}

cs_usage() {
    cat <<EOF
catSafety v${CS_VERSION} — 防火墙 / 安全工具

用法:
  catSafety menu                          交互菜单
  catSafety status                        总览
  catSafety takeover [--dry-run|--manifest] [--yes] [--stop-foreign] [--delete-inet-filter] [--no-import]
                                          接管：默认只导入/启用，不默认停用第三方或删外来 nft 表
  catSafety sync [--prune] [--dry-run]    同步三内核端口
  catSafety guard                         执行一次 SSH 守护（供 timer 调用）
  catSafety ssh {status|protect}          SSH 检查/放行
  catSafety backend {ufw|nft|iptables|status}
  catSafety enable | disable | panic      启用/停用/紧急放行
  catSafety open <owner> <port[-end][/proto]|proto:port> [--family v4|v6|both] [--lease 秒] [--tag 标签] [--token 幂等token] [--json]
  catSafety close <owner> <port[-end][/proto]|proto:port> [--family v4|v6|both] [--token 幂等token] [--json]
  catSafety port open|close ...           同上（推荐入口）
  catSafety list                          账本列表
  catSafety check                         漂移检查
  catSafety autosync                      立即按监听状态对账（开/关端口）
  catSafety autoscan [report|allow|off|status]  默认 report（只报告）；allow 仅按 $CS_AUTOSCAN_ALLOW_FILE 显式 allowlist 放行
  catSafety autoclose [on|off|status]     自动回收（监听消失后关闭）
  catSafety owner-set <owner> <tcp:8080|udp:51820|8080>...   声明式端口清单
  catSafety owner-clear <owner>           删除清单并回收端口
  catSafety reconcile                     立即按清单对账
  catSafety switch <ufw|nft|iptables>     切换后端（账本保留）
  catSafety json [v2|--v2]                状态 JSON v2（默认；含逐端口记录/能力/Docker）
  catSafety json v1|--v1                  旧版 v1 字段兼容输出
  catSafety plan [--json]                 只读计划（待新增/回收/补规则；不写规则）
  catSafety diff [--json]                 只读漂移报告
  catSafety verify [--json]               校验 SSH/Web/账本规则双栈与能力（失败退出非 0）
  catSafety docker                        列出 Docker 发布端口与绕过 INPUT 警告
  catSafety ledger migrate                账本升级为 v2 8 列（备份旧账本，幂等）
  catSafety migrate                       同上
  catSafety enabled                       是否已启用（退出码）
  catSafety f2b {install|status|check|unban <ip|all>|whitelist <ip>}
  catSafety backup | restore <dir>
  catSafety install-guard | install-restore
  catSafety selfcheck
EOF
}

cs_cli() {
    local cmd="${1:-menu}"
    case "$cmd" in
        menu) cs_loading; main_menu ;;
        status) cs_status ;;
        takeover) shift; cs_takeover "$@" ;;
        sync) shift; cs_kernel_sync "$@" ;;
        import-listening) cs_import_listening ;;
        autosync)
            local _i _rc
            for _i in 1 2 3 4 5 6 7 8 9 10; do
                cs_autosync; _rc=$?
                [[ $_rc -ne 3 ]] && break
                sleep 1
            done
            if [[ ${_rc:-0} -eq 3 ]]; then warn "对账忙（guard 正在执行），稍后再试"; fi
            return 0 ;;
        reconcile) cs_owners_sync ;;
        switch) shift; cs_switch "${1:?backend: ufw|nft|iptables|firewalld}" ;;
        json|status-json)
            shift
            case "${1:-v2}" in
                --v1|v1) cs_status_json_v1 ;;
                --v2|v2|"") cs_status_json_v2 ;;
                *) err "json 版本只能是 v1|v2"; return 2 ;;
            esac ;;
        verify) shift; cs_verify "$@" ;;
        plan) shift; cs_plan_report "$@" ;;
        diff) shift; cs_diff_report "$@" ;;
        docker) cs_docker_report ;;
        ledger)
            shift
            case "${1:-}" in
                migrate) cs_ledger_migrate ;;
                *) echo "用法: catSafety ledger migrate"; return 2 ;;
            esac ;;
        migrate) cs_ledger_migrate ;;
        owner-set) shift; cs_owner_set "$@" ;;
        owner-clear) shift; cs_owner_clear "${1:?owner}" ;;
        owners) ls -1 "$CS_OWNERS_DIR"/*.ports 2>/dev/null | xargs -r -n1 basename | sed 's/\.ports$//' ;;

        port)
            shift
            case "${1:-list}" in
                open)
                    shift
                    cs_port_cmd open api "$@" ;;
                close)
                    shift
                    cs_port_cmd close api "$@" ;;
                list)  cs_ports_list ;;
                *)     cs_usage ;;
            esac ;;
        autoscan)
            shift
            case "${1:-status}" in
                on|allow) cs_autoscan_set allow; ok "自动扫描=allow（仅按显式 allowlist 放行）" ;;
                off)      cs_autoscan_set off; warn "自动扫描已关闭" ;;
                report)   cs_autoscan_set report; ok "自动扫描=report（只报告，不自动放行）" ;;
                status|"") echo "$(cs_autoscan_mode)" ;;
                *) echo "用法: catSafety autoscan [report|allow|off|status]" ;;
            esac ;;
        autoclose)
            shift
            case "${1:-status}" in
                on)  cs_autoclose_set 1; ok "自动回收已开启" ;;
                off) cs_autoclose_set 0; warn "自动回收已关闭（只开不关）" ;;
                status|"") cs_autoclose_on && echo 开 || echo 关 ;;
                *) echo "用法: catSafety autoclose [on|off|status]" ;;
            esac ;;
        prune-legacy) cs_ledger_prune_legacy ;;
        guard) cs_guard ;;
        apply) cs_apply ;;
        ssh)
            shift
            case "${1:-status}" in
                status) cs_ssh_status ;;
                protect) cs_ssh_protect ;;
                *) cs_ssh_status ;;
            esac ;;
        backend)
            shift
            case "${1:-status}" in
                ufw|nft|iptables|firewalld) cs_backend_set "$1" && ok "后端 -> $1" ;;
                status|"") echo "$(cs_backend_get)" ;;
                *) err "未知后端"; return 1 ;;
            esac ;;
        enabled) [[ "$(cs_enabled_get)" == "1" ]] ;;
        enable) cs_enable ;;
        disable) cs_disable ;;
        panic) cs_panic ;;
        open)
            shift
            cs_port_cmd open cli "$@" ;;
        close)
            shift
            cs_port_cmd close cli "$@" ;;
        list) cs_ports_list ;;
        check) cs_drift_check ;;
        f2b)
            shift
            case "${1:-status}" in
                install) cs_f2b_install ;;
                status) cs_f2b_status ;;
                unban) shift; cs_f2b_unban "${1:-all}" ;;
                whitelist) shift; cs_f2b_whitelist "${1:?ip}" ;;
                check) cs_f2b_check ;;
                *) cs_f2b_status ;;
            esac ;;
        backup) cs_backup ;;
        restore) shift; cs_restore "${1:?dir}" ;;
        install-guard) cs_install_guard ;;
        install-restore) cs_install_restore_unit ;;
        selfcheck) cs_selfcheck ;;
        version|-v|--version) echo "catSafety $CS_VERSION" ;;
        help|-h|--help) cs_usage ;;
        *) cs_usage; return 1 ;;
    esac
}

cs_root_check
cs_ledger_init
if [[ "${BASH_SOURCE[0]:-}" == "${0}" ]]; then
    cs_cli "$@"
fi
