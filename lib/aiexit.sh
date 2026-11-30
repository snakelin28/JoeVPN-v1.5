#!/usr/bin/env bash
# lib/aiexit.sh — 每人一个固定的 AI 出口（v1.5.4）
#
# 大家照旧连本机节点；只有 AI 域名（ChatGPT / Claude / Gemini …）按登录用户名
# 送到他自己的出口，其它流量（Netflix、YouTube…）不变。
#
# 出口三种：
#   local        本机主 IP（不绑定，和平时一样从主 IP 出去）
#   本机额外 IPv4 已经挂在网卡上的第二个、第三个 IP（inet4_bind_address）
#   vless://…    另一台 JoeVPN 机器的 Reality 链接（AI 从那台机器出去）
#
# 防 IP 跳动（锁定）：
#   1. 分配过的人默认锁定：改出口 / 取消分配必须加 --force（面板里要输入他的名字确认）。
#   2. 出口挂了不回退：这个人的 AI 直接打不开，不会改从本机出去。
#   3. 记住每个出口的实际 IP：定时器每 15 分钟经出口测一次；IP 变了就把用这个出口的人的 AI 暂停（直接拒绝），
#      机主确认（user.sh ai accept）后才放行。
#   4. 有人在用的出口不能删；换链接要 --force，换完新 IP 和记录的不一样也会先暂停。
#   5. 设置存在 ai.conf（chmod 600，不进 GitHub，backup.sh / restore.sh 带上），重跑 install.sh、加人删人都不丢。
#
# 每个分配了出口的人一个出站 aiu-<名字>，带他的流量标记，AI 流量照样算进各人统计。
# 每个出口还有一个只听 127.0.0.1 的测试入口（AI_TEST_PORT_BASE 起，默认 10820），测 IP 用。

AI_FILE="${PROJECT_DIR}/ai.conf"
AI_DEFAULT_DOMAINS="openai.com chatgpt.com oaistatic.com oaiusercontent.com sora.com anthropic.com claude.ai claude.com claudeusercontent.com gemini.google.com aistudio.google.com generativelanguage.googleapis.com"
: "${AI_TEST_PORT_BASE:=10820}"
AICHECK_SERVICE="/etc/systemd/system/joevpn-aicheck.service"
AICHECK_TIMER="/etc/systemd/system/joevpn-aicheck.timer"

_valid_exit_id() { [[ "$1" =~ ^[a-z][a-z0-9]{0,9}$ ]]; }

load_ai() {
    AI_DOMAINS=""
    AIX_ID=(); AIX_NAME=(); AIX_ADDR=(); AIX_IP=(); AIX_HOLD=(); AIX_SEEN=(); AIX_CHECKED=()
    AIU_NAME=(); AIU_EXIT=(); AIU_SINCE=(); AIU_UDP=()
    # shellcheck source=/dev/null
    [[ -f "${AI_FILE}" ]] && source "${AI_FILE}"
    : "${AI_DOMAINS:=${AI_DEFAULT_DOMAINS}}"
    local n="${#AIX_ID[@]}" k
    for k in AIX_NAME AIX_ADDR AIX_IP AIX_HOLD AIX_SEEN AIX_CHECKED; do
        local -n _a="${k}"
        while (( ${#_a[@]} < n )); do _a+=(""); done
        unset -n _a
    done
    while (( ${#AIU_SINCE[@]} < ${#AIU_NAME[@]} )); do AIU_SINCE+=(""); done
    while (( ${#AIU_UDP[@]} < ${#AIU_NAME[@]} )); do AIU_UDP+=("1"); done   # 旧文件没有这列：默认开
}

_ai_arr() {   # _ai_arr 变量名 → 一行 NAME=( 'a' 'b' )
    local -n _r="$1"
    printf '%s=(' "$1"
    local x
    for x in "${_r[@]}"; do printf ' %q' "${x}"; done
    printf ' )\n'
}

_write_ai() {
    local tmp
    tmp="$(mktemp "${AI_FILE}.XXXXXX")"
    {
        echo "# JoeVPN 每人 AI 出口（由 user.sh ai / 面板维护）——含出口机凭据，别外传、别传 GitHub，别手动改"
        printf 'AI_DOMAINS=%q\n' "${AI_DOMAINS}"
        _ai_arr AIX_ID; _ai_arr AIX_NAME; _ai_arr AIX_ADDR; _ai_arr AIX_IP
        _ai_arr AIX_HOLD; _ai_arr AIX_SEEN; _ai_arr AIX_CHECKED
        _ai_arr AIU_NAME; _ai_arr AIU_EXIT; _ai_arr AIU_SINCE; _ai_arr AIU_UDP
    } > "${tmp}"
    chmod 600 "${tmp}"
    mv -f "${tmp}" "${AI_FILE}"
}

# 出口编号 → 下标（放进全局 AXI；没有返回 1）
_ai_exit_idx() {
    local i
    for i in "${!AIX_ID[@]}"; do [[ "${AIX_ID[$i]}" == "$1" ]] && { AXI="${i}"; return 0; }; done
    return 1
}
# 用户名 → 分配表下标（全局 AUI）
_ai_user_idx() {
    local i
    for i in "${!AIU_NAME[@]}"; do [[ "${AIU_NAME[$i]}" == "$1" ]] && { AUI="${i}"; return 0; }; done
    return 1
}
ai_user_exit() { _ai_user_idx "$1" && echo "${AIU_EXIT[$AUI]}"; return 0; }

_ai_kind() {   # 出口地址 → local / bind / vless
    case "$1" in
        local) echo local ;;
        vless://*) echo vless ;;
        *) echo bind ;;
    esac
}
_ai_addr_label() {   # 给人看的地址（不带凭据）
    case "$(_ai_kind "$1")" in
        local) echo "本机主 IP" ;;
        bind)  echo "本机 $1" ;;
        vless) landing_parse "$1" 2>/dev/null && echo "${LP_HOST}:${LP_PORT}" || echo "链接有问题" ;;
    esac
}
_ai_users_of() {   # 出口编号 → 用它的人（空格分隔）
    local i out=()
    for i in "${!AIU_NAME[@]}"; do [[ "${AIU_EXIT[$i]}" == "$1" ]] && out+=("${AIU_NAME[$i]}"); done
    echo "${out[*]}"
}
_ai_test_port() { echo $(( AI_TEST_PORT_BASE + $1 )); }

_ai_check_addr() {   # 校验出口地址；vless 会顺带设好 LP_*
    case "$(_ai_kind "$1")" in
        local) return 0 ;;
        vless) landing_parse "$1" ;;
        bind)
            _is_ipv4 "$1" || { log_err "出口要写 local、本机 IPv4，或 vless:// 开头的 Reality 链接：$1"; return 1; }
            _ip_on_host "$1" || { log_err "$1 不在本机网卡上。先把这个 IP 挂到系统里（ip -4 addr 能看到）再加"; return 1; } ;;
    esac
}

ai_has_exits() { (( ${#AIX_ID[@]} > 0 )); }

# ---------- 渲染 sing-box 配置用的 JSON 片段 ----------
_ai_outbound() {   # _ai_outbound 标签 地址 [mark] [给 vless 用的本机绑定 IP]
    local tag="$1" addr="$2" mark="${3:-}" line
    case "$(_ai_kind "${addr}")" in
        local|bind)
            line="    { \"type\": \"direct\", \"tag\": \"${tag}\""
            [[ -n "${mark}" ]] && line+=", \"routing_mark\": ${mark}"
            [[ "$(_ai_kind "${addr}")" == "bind" ]] && line+=", \"inet4_bind_address\": \"${addr}\""
            printf ',\n%s }' "${line}" ;;
        vless)
            landing_parse "${addr}" || return 1
            _land_outbound "${tag}" "${mark}" "${4:-}" | sed 's/"flow": "\([^"]*\)"/"flow": "\1", "packet_encoding": "xudp"/' ;;
    esac
}

ai_json_outbounds() {
    ai_has_exits || return 0
    local k i x mark
    for k in "${!AIX_ID[@]}"; do
        _ai_outbound "ai-${AIX_ID[$k]}" "${AIX_ADDR[$k]}"
    done
    for i in "${!U_NAME[@]}"; do
        x="$(ai_user_exit "${U_NAME[$i]}")"
        [[ -n "${x}" ]] && _ai_exit_idx "${x}" || continue
        mark=""
        [[ "${ENABLE_TRAFFIC_STATS}" == "1" ]] && mark="$(user_mark "${i}")"
        _ai_outbound "aiu-${U_NAME[$i]}" "${AIX_ADDR[$AXI]}" "${mark}" "${U_BIND[$i]}"
    done
}

ai_json_inbounds() {
    ai_has_exits || return 0
    local k
    for k in "${!AIX_ID[@]}"; do
        printf ',\n    { "type": "mixed", "tag": "ai-test-%s", "listen": "127.0.0.1", "listen_port": %s }' \
            "${AIX_ID[$k]}" "$(_ai_test_port "${k}")"
    done
}

_ai_domains_json() {
    local d out=()
    for d in ${AI_DOMAINS}; do out+=("\"${d}\""); done
    (IFS=,; printf '%s' "${out[*]}")
}
_ai_names_json() { local n out=(); for n in "$@"; do out+=("\"${n}\""); done; (IFS=,; printf '%s' "${out[*]}"); }

# 路由规则（每条一行，逗号由调用方拼）。排在落地机和 resolve 前面。
ai_json_rules() {
    ai_has_exits || return 0
    local k i x doms out=() assigned=() held=() go=()
    for k in "${!AIX_ID[@]}"; do
        out+=("      { \"inbound\": [ \"ai-test-${AIX_ID[$k]}\" ], \"outbound\": \"ai-${AIX_ID[$k]}\" }")
    done
    for i in "${!U_NAME[@]}"; do
        x="$(ai_user_exit "${U_NAME[$i]}")"
        [[ -n "${x}" ]] || continue
        assigned+=("${U_NAME[$i]}")
        # 出口不存在或被暂停（IP 变了）→ 拒绝，绝不回退到本机
        if ! _ai_exit_idx "${x}" || [[ "${AIX_HOLD[$AXI]}" == "1" ]]; then
            held+=("${U_NAME[$i]}")
        else
            go+=("${U_NAME[$i]}")
        fi
    done
    if (( ${#assigned[@]} > 0 )); then
        doms="$(_ai_domains_json)"
        out+=("      { \"auth_user\": [ $(_ai_names_json "${assigned[@]}") ], \"domain_suffix\": [ ${doms} ], \"network\": [ \"udp\" ], \"port\": [ 443 ], \"action\": \"reject\" }")
        (( ${#held[@]} > 0 )) && out+=("      { \"auth_user\": [ $(_ai_names_json "${held[@]}") ], \"domain_suffix\": [ ${doms} ], \"action\": \"reject\" }")
        for x in "${go[@]}"; do
            out+=("      { \"auth_user\": [ \"${x}\" ], \"domain_suffix\": [ ${doms} ], \"outbound\": \"aiu-${x}\" }")
        done
    fi
    (IFS=$'\n'; printf '%s' "${out[*]}" | sed '$!s/$/,/')
}

# v1.5.4b WebRTC / UDP 跟 AI 出口（每人开关，默认开）：
# 分配了出口、开了 UDP 的人，除 53（DNS）和 443（QUIC，YouTube 等）以外的 UDP 也走他的 AI 出口，
# 这样 WebRTC（STUN、ChatGPT 语音）看到的 IP 和 AI 网站一致。
# 排在 resolve 和内网拒绝**后面**：先解析、先拦内网，再送出口（不会经出口碰到本机 UDP 服务）。
# 出口暂停（IP 变了）或不存在 → 这些 UDP 也直接拒绝，不回退。
ai_json_udp_rules() {
    ai_has_exits || return 0
    local i n x out=() held=()
    local ports='"port_range": [ "1:52", "54:442", "444:65535" ]'
    for i in "${!U_NAME[@]}"; do
        n="${U_NAME[$i]}"
        x="$(ai_user_exit "${n}")"
        [[ -n "${x}" ]] || continue
        _ai_user_idx "${n}"
        [[ "${AIU_UDP[$AUI]}" == "0" ]] && continue
        if ! _ai_exit_idx "${x}" || [[ "${AIX_HOLD[$AXI]}" == "1" ]]; then
            held+=("${n}")
        else
            out+=("      { \"auth_user\": [ \"${n}\" ], \"network\": [ \"udp\" ], ${ports}, \"outbound\": \"aiu-${n}\" }")
        fi
    done
    (( ${#held[@]} > 0 )) && out=("      { \"auth_user\": [ $(_ai_names_json "${held[@]}") ], \"network\": [ \"udp\" ], ${ports}, \"action\": \"reject\" }" "${out[@]}")
    (( ${#out[@]} > 0 )) || return 0
    (IFS=$'\n'; printf '%s' "${out[*]}" | sed '$!s/$/,/')
}

ai_set_udp() {   # ai_set_udp 名字 on|off
    local name="$1" v
    case "$2" in on|1) v=1 ;; off|0) v=0 ;; *) log_err "要写 on 或 off"; exit 1 ;; esac
    _ai_user_idx "${name}" || { log_err "${name} 还没分配 AI 出口，先 bash user.sh ai set ${name} <出口>"; exit 1; }
    if [[ "${AIU_UDP[$AUI]}" == "${v}" ]]; then log_info "${name} 本来就是这样，没改"; AI_UNCHANGED=1; return 0; fi
    AIU_UDP[AUI]="${v}"
    _write_ai
    if [[ "${v}" == 1 ]]; then
        log_ok "${name} 的 WebRTC / UDP 也走 AI 出口 ${AIU_EXIT[$AUI]}（STUN、ChatGPT 语音和 AI 网站同一个 IP）"
    else
        log_ok "${name} 的 WebRTC / UDP 改回走默认出口（AI 网站照旧走 ${AIU_EXIT[$AUI]}）"
    fi
}

# ---------- 测出口 IP ----------
_ai_measure() {   # _ai_measure 下标 → 打印 IP；测不到返回 1
    local port url ip try
    port="$(_ai_test_port "$1")"
    for try in 1 2; do
        for url in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip; do
            ip="$(curl -fsS4 -m 8 -x "http://127.0.0.1:${port}" "${url}" 2>/dev/null | tr -d '[:space:]' || true)"
            _is_ipv4 "${ip}" && { echo "${ip}"; return 0; }
        done
        sleep 2
    done
    return 1
}

# ai_check [编号] → 测一遍，结果写进 ai.conf。
# 某个出口的 IP 和记录的不一样 → 暂停（AIX_HOLD=1）。需要重载 sing-box 时 AI_NEED_APPLY=1
ai_check() {
    local only="${1:-}" k ip now users
    AI_NEED_APPLY=0
    ai_has_exits || { log_info "还没有 AI 出口"; return 0; }
    now="$(TZ="${EXPIRE_TZ:-Asia/Shanghai}" date '+%F %H:%M')"
    for k in "${!AIX_ID[@]}"; do
        [[ -n "${only}" && "${AIX_ID[$k]}" != "${only}" ]] && continue
        users="$(_ai_users_of "${AIX_ID[$k]}")"
        if ! ip="$(_ai_measure "${k}")"; then
            log_warn "${AIX_NAME[$k]}（${AIX_ID[$k]}）：测不到出口 IP（出口机关了 / 被墙 / 测 IP 的网站连不上）。用它的人 AI 暂时打不开，不会改从别的 IP 出去"
            AIX_CHECKED[k]="${now} 测不到"
            continue
        fi
        AIX_SEEN[k]="${ip}"; AIX_CHECKED[k]="${now}"
        if [[ -z "${AIX_IP[$k]}" ]]; then
            AIX_IP[k]="${ip}"
            log_ok "${AIX_NAME[$k]}（${AIX_ID[$k]}）：出口 IP ${ip}，已记录并锁定"
        elif [[ "${ip}" == "${AIX_IP[$k]}" ]]; then
            if [[ "${AIX_HOLD[$k]}" == "1" ]]; then
                [[ "${AI_QUIET_SAME:-0}" == "1" ]] || log_warn "${AIX_NAME[$k]}（${AIX_ID[$k]}）：IP 又回到 ${ip}，但仍是暂停状态，确认后恢复： bash user.sh ai accept ${AIX_ID[$k]}"
            else
                log_ok "${AIX_NAME[$k]}（${AIX_ID[$k]}）：出口 IP ${ip}，和锁定的一样${users:+（${users// /、}）}"
            fi
        else
            if [[ "${AIX_HOLD[$k]}" != "1" ]]; then
                AIX_HOLD[k]="1"; AI_NEED_APPLY=1
            fi
            log_err "${AIX_NAME[$k]}（${AIX_ID[$k]}）：出口 IP 从 ${AIX_IP[$k]} 变成了 ${ip}！${users:+${users// /、} 的 AI 已暂停。}确认没问题再放行： bash user.sh ai accept ${AIX_ID[$k]}"
        fi
    done
    _write_ai
}

# ---------- user.sh ai 的各个操作（只改 ai.conf，生效靠 apply_all）----------
ai_add() {   # ai_add 编号 地址 [名称]
    local id="$1" addr="$2" name="${3:-}" k
    _valid_exit_id "${id}" || { log_err "出口编号：小写字母开头，小写字母/数字，最长 10 位（例：la、sg、tokyo2）"; exit 1; }
    _ai_exit_idx "${id}" && { log_err "已经有出口 ${id} 了"; exit 1; }
    _ai_check_addr "${addr}" || exit 1
    for k in "${!AIX_ADDR[@]}"; do
        [[ "${AIX_ADDR[$k]}" == "${addr}" ]] && { log_err "这个出口已经加过了：${AIX_ID[$k]}（${AIX_NAME[$k]}）"; exit 1; }
    done
    : "${name:=$( [[ "${addr}" == local ]] && echo 本机 || echo "${id}" )}"
    [[ "${name}" =~ ^[^\"\\\$\`]{1,30}$ ]] || { log_err "名称最长 30 字，不能有引号、反斜杠、\$、\`"; exit 1; }
    AIX_ID+=("${id}"); AIX_NAME+=("${name}"); AIX_ADDR+=("${addr}")
    AIX_IP+=(""); AIX_HOLD+=("0"); AIX_SEEN+=(""); AIX_CHECKED+=("")
    _write_ai
    log_ok "已添加 AI 出口 ${name}（${id}，$(_ai_addr_label "${addr}")）"
}

ai_del() {
    local id="$1" users k
    _ai_exit_idx "${id}" || { log_err "没有出口 ${id}"; exit 1; }
    users="$(_ai_users_of "${id}")"
    if [[ -n "${users}" ]]; then
        log_err "${users// /、} 还在用 ${id}，不能删。先把他们改到别的出口： bash user.sh ai set <名字> <别的出口> --force"
        exit 1
    fi
    local a=() b=() c=() d=() e=() f=() g=()
    for k in "${!AIX_ID[@]}"; do
        (( k == AXI )) && continue
        a+=("${AIX_ID[$k]}"); b+=("${AIX_NAME[$k]}"); c+=("${AIX_ADDR[$k]}"); d+=("${AIX_IP[$k]}")
        e+=("${AIX_HOLD[$k]}"); f+=("${AIX_SEEN[$k]}"); g+=("${AIX_CHECKED[$k]}")
    done
    AIX_ID=("${a[@]}"); AIX_NAME=("${b[@]}"); AIX_ADDR=("${c[@]}"); AIX_IP=("${d[@]}")
    AIX_HOLD=("${e[@]}"); AIX_SEEN=("${f[@]}"); AIX_CHECKED=("${g[@]}")
    _write_ai
    log_ok "已删除 AI 出口 ${id}"
}

ai_replace() {   # ai_replace 编号 新地址 force
    local id="$1" addr="$2" force="${3:-0}" users
    _ai_exit_idx "${id}" || { log_err "没有出口 ${id}"; exit 1; }
    _ai_check_addr "${addr}" || exit 1
    users="$(_ai_users_of "${id}")"
    if [[ -n "${users}" && "${force}" != "1" ]]; then
        log_err "${users// /、} 锁定在 ${id} 上。换地址很可能让他们的 AI IP 变掉；确定要换，加 --force"
        exit 1
    fi
    AIX_ADDR[AXI]="${addr}"
    _write_ai
    log_ok "出口 ${id} 已换成 $(_ai_addr_label "${addr}")。马上会测一次新 IP：和锁定的不一样会先暂停，确认后再放行"
}

ai_rename() {
    local id="$1" name="$2"
    _ai_exit_idx "${id}" || { log_err "没有出口 ${id}"; exit 1; }
    [[ "${name}" =~ ^[^\"\\\$\`]{1,30}$ ]] || { log_err "名称最长 30 字，不能有引号、反斜杠、\$、\`"; exit 1; }
    AIX_NAME[AXI]="${name}"
    _write_ai
    log_ok "出口 ${id} 改名为 ${name}"
}

ai_assign() {   # ai_assign 名字 出口编号|- force
    local name="$1" id="$2" force="${3:-0}" cur
    user_index "${name}" >/dev/null || { log_err "没有用户 ${name}"; exit 1; }
    if [[ "${id}" != "-" ]]; then
        _ai_exit_idx "${id}" || { log_err "没有出口 ${id}（先 bash user.sh ai add …）"; exit 1; }
    fi
    cur="$(ai_user_exit "${name}")"
    if [[ "${cur}" == "${id}" || ( -z "${cur}" && "${id}" == "-" ) ]]; then
        log_info "${name} 本来就是这样，没改"; AI_UNCHANGED=1; return 0
    fi
    if [[ -n "${cur}" && "${force}" != "1" ]]; then
        log_err "${name} 的 AI 出口锁定在 ${cur}。改了他的 AI IP 会变（ChatGPT / Claude 可能要重新验证）；确定要改，加 --force"
        exit 1
    fi
    if [[ "${id}" == "-" ]]; then
        ai_forget_user "${name}"
        log_ok "已取消 ${name} 的 AI 出口（AI 改回跟着他的默认出口走）"
        return 0
    fi
    if _ai_user_idx "${name}"; then
        AIU_EXIT[AUI]="${id}"; AIU_SINCE[AUI]="$(_today)"
    else
        AIU_NAME+=("${name}"); AIU_EXIT+=("${id}"); AIU_SINCE+=("$(_today)"); AIU_UDP+=("1")
    fi
    _write_ai
    _ai_exit_idx "${id}"
    log_ok "${name} 的 AI 固定走 ${AIX_NAME[$AXI]}（${id}${AIX_IP[$AXI]:+，${AIX_IP[$AXI]}}），已锁定"
    [[ "${AIX_HOLD[$AXI]}" == "1" ]] && log_warn "这个出口现在是暂停状态（IP 变了），${name} 的 AI 先打不开，确认后放行： bash user.sh ai accept ${id}"
    return 0
}

# 删用户时顺手清掉他的分配（不重载）
ai_forget_user() {
    _ai_user_idx "$1" || return 0
    local i a=() b=() c=() d=()
    for i in "${!AIU_NAME[@]}"; do
        (( i == AUI )) && continue
        a+=("${AIU_NAME[$i]}"); b+=("${AIU_EXIT[$i]}"); c+=("${AIU_SINCE[$i]}"); d+=("${AIU_UDP[$i]}")
    done
    AIU_NAME=("${a[@]}"); AIU_EXIT=("${b[@]}"); AIU_SINCE=("${c[@]}"); AIU_UDP=("${d[@]}")
    _write_ai
}

ai_accept() {   # 确认出口的新 IP，恢复
    local id="$1"
    _ai_exit_idx "${id}" || { log_err "没有出口 ${id}"; exit 1; }
    if [[ "${AIX_HOLD[$AXI]}" != "1" ]]; then
        log_info "${id} 没有被暂停"; AI_UNCHANGED=1; return 0
    fi
    [[ -n "${AIX_SEEN[$AXI]}" ]] || { log_err "还没测到 ${id} 的新 IP，先 bash user.sh ai check ${id}"; exit 1; }
    log_ok "${id} 的锁定 IP：${AIX_IP[$AXI]:-（无）} → ${AIX_SEEN[$AXI]}，已恢复"
    AIX_IP[AXI]="${AIX_SEEN[$AXI]}"; AIX_HOLD[AXI]="0"
    _write_ai
}

ai_set_domains() {
    local d
    if [[ "${1:-}" == "default" ]]; then d="${AI_DEFAULT_DOMAINS}"; else d="$(landing_clean_domains "$@")" || exit 1; fi
    AI_DOMAINS="${d}"
    _write_ai
    log_ok "走 AI 出口的域名（$(wc -w <<<"${AI_DOMAINS}") 个）：${AI_DOMAINS}"
}

ai_show() {
    if ! ai_has_exits; then
        echo "  还没有 AI 出口。添加： bash user.sh ai add <编号> <local|本机IP|'vless://…'> [名称]"
        return 0
    fi
    local k st i u x
    echo "  AI 出口："
    for k in "${!AIX_ID[@]}"; do
        st="正常"; [[ -z "${AIX_IP[$k]}" ]] && st="还没测到 IP"
        [[ "${AIX_HOLD[$k]}" == "1" ]] && st="已暂停：IP 从 ${AIX_IP[$k]} 变成 ${AIX_SEEN[$k]}"
        u="$(_ai_users_of "${AIX_ID[$k]}")"
        echo "    $(_pad "${AIX_ID[$k]}" 8)$(_pad "${AIX_NAME[$k]}" 18)$(_pad "$(_ai_addr_label "${AIX_ADDR[$k]}")" 24)IP ${AIX_IP[$k]:-?}  ${st}${u:+  用的人：${u// /、}}"
    done
    echo "  分配（🔒 = 锁定，改要 --force）："
    for i in "${!U_NAME[@]}"; do
        x="$(ai_user_exit "${U_NAME[$i]}")"
        if [[ -n "${x}" ]]; then _ai_user_idx "${U_NAME[$i]}"; echo "    $(_pad "${U_NAME[$i]}" 18)🔒 ${x}$([[ "${AIU_UDP[$AUI]}" == 0 ]] && echo "（WebRTC/UDP 走默认出口）" || echo "（含 WebRTC/UDP）")"; else echo "    $(_pad "${U_NAME[$i]}" 18)— 没分配（AI 跟着默认出口）"; fi
    done
    echo "  走 AI 出口的域名：${AI_DOMAINS}"
}

# 给面板读（制表符分隔；不输出凭据）
ai_dump() {
    local k i x
    printf 'D\t%s\n' "${AI_DOMAINS}"
    for k in "${!AIX_ID[@]}"; do
        printf 'X\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "${AIX_ID[$k]}" "${AIX_NAME[$k]}" "$(_ai_kind "${AIX_ADDR[$k]}")" \
            "$(_ai_addr_label "${AIX_ADDR[$k]}")" "${AIX_IP[$k]:--}" "${AIX_HOLD[$k]:-0}" "${AIX_SEEN[$k]:--}" "${AIX_CHECKED[$k]:--}" "$(_ai_users_of "${AIX_ID[$k]}")"
    done
    for i in "${!U_NAME[@]}"; do
        x="$(ai_user_exit "${U_NAME[$i]}")"
        [[ -n "${x}" ]] && { _ai_user_idx "${U_NAME[$i]}"; printf 'U\t%s\t%s\t%s\t%s\n' "${U_NAME[$i]}" "${x}" "${AIU_SINCE[$AUI]:--}" "${AIU_UDP[$AUI]:-1}"; }
    done
    return 0
}

# ---------- 定时器：每 15 分钟测一次出口 IP（变了才重载，没变什么都不动）----------
setup_aicheck_timer() {
    local svc tmr changed=0
    svc="[Unit]
Description=JoeVPN: check each AI exit still has its locked IP
After=network-online.target sing-box.service

[Service]
Type=oneshot
ExecStart=/bin/bash ${PROJECT_DIR}/user.sh ai auto-check
"
    tmr="[Unit]
Description=JoeVPN: AI exit IP check every 15 minutes

[Timer]
OnBootSec=3min
OnUnitActiveSec=15min

[Install]
WantedBy=timers.target
"
    [[ "$(cat "${AICHECK_SERVICE}" 2>/dev/null)" == "${svc%$'\n'}" ]] || { printf '%s' "${svc}" > "${AICHECK_SERVICE}"; changed=1; }
    [[ "$(cat "${AICHECK_TIMER}" 2>/dev/null)" == "${tmr%$'\n'}" ]]   || { printf '%s' "${tmr}" > "${AICHECK_TIMER}"; changed=1; }
    (( changed )) && systemctl daemon-reload
    systemctl is-enabled --quiet joevpn-aicheck.timer 2>/dev/null && systemctl is-active --quiet joevpn-aicheck.timer 2>/dev/null \
        || systemctl enable --now joevpn-aicheck.timer >/dev/null 2>&1 || log_warn "AI 出口检查定时器没开起来：systemctl status joevpn-aicheck.timer"
}
