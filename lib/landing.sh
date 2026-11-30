#!/usr/bin/env bash
# lib/landing.sh — 落地机：指定域名经另一台 VPS 出去（v1.5.3）
#
# 典型用法：洛杉矶做入口，香港电视台（ViuTV / myTV SUPER / Now / RTHK）的域名
# 转给 DMIT 香港出去，其它照旧从洛杉矶直连。客户端不用改。
#
# 设置存在项目目录的 landing.conf（含落地机凭据，chmod 600，不进 GitHub），由 user.sh land 维护：
#   LAND_ENABLED=1
#   LAND_NAME="DMIT 香港"
#   LAND_LINK="vless://…"        落地机的 Reality 分享链接（JoeVPN 装的机器 links.txt 第一条）
#   LAND_DOMAINS="viu.tv …"      走落地的域名（含子域名），空格分隔
#
# 每个用户一个落地出站（带他的流量标记），所以走落地的流量也算进各人的统计。
# 落地域名的 QUIC（UDP 443）直接拒绝，浏览器 / App 会马上改用 TCP，比 UDP 转发更稳。

LANDING_FILE="${PROJECT_DIR}/landing.conf"
LAND_DEFAULT_DOMAINS="mytvsuper.com tvb.com viu.tv viu.com nowe.com now.com rthk.hk"

load_landing() {
    LAND_ENABLED=0; LAND_NAME=""; LAND_LINK=""; LAND_DOMAINS=""
    # shellcheck source=/dev/null
    [[ -f "${LANDING_FILE}" ]] && source "${LANDING_FILE}"
    : "${LAND_DOMAINS:=${LAND_DEFAULT_DOMAINS}}"
    LAND_OK=0
    if [[ -n "${LAND_LINK}" ]] && landing_parse "${LAND_LINK}" 2>/dev/null; then
        LAND_OK=1
    fi
}

landing_active() { [[ "${LAND_ENABLED}" == "1" && "${LAND_OK}" == "1" ]]; }

_write_landing() {
    local tmp
    tmp="$(mktemp "${LANDING_FILE}.XXXXXX")"
    {
        echo "# JoeVPN 落地机设置（由 user.sh land / 面板维护）——含落地机凭据，别外传、别传 GitHub"
        printf 'LAND_ENABLED=%q\n' "${LAND_ENABLED}"
        printf 'LAND_NAME=%q\n' "${LAND_NAME}"
        printf 'LAND_LINK=%q\n' "${LAND_LINK}"
        printf 'LAND_DOMAINS=%q\n' "${LAND_DOMAINS}"
    } > "${tmp}"
    chmod 600 "${tmp}"
    mv -f "${tmp}" "${LANDING_FILE}"
}

# 拆 vless Reality 链接 → LP_UUID LP_HOST LP_PORT LP_SNI LP_PBK LP_SID LP_FP LP_FLOW
landing_parse() {
    local link="${1%%#*}" rest hostport query
    [[ "${link}" == vless://* ]] || { log_err "只支持 vless:// 开头的 Reality 链接"; return 1; }
    rest="${link#vless://}"
    LP_UUID="${rest%%@*}"; rest="${rest#*@}"
    hostport="${rest%%\?*}"; query="${rest#*\?}"
    [[ "${hostport}" == "${rest}" ]] && query=""
    LP_HOST="${hostport%:*}"; LP_PORT="${hostport##*:}"
    LP_HOST="${LP_HOST#[}"; LP_HOST="${LP_HOST%]}"      # [IPv6]
    _lq() { tr '&' '\n' <<<"${query}" | sed -n "s/^$1=//p" | head -1; }
    LP_SNI="$(_lq sni)"; LP_PBK="$(_lq pbk)"; LP_SID="$(_lq sid)"
    LP_FP="$(_lq fp)"; LP_FLOW="$(_lq flow)"
    local sec; sec="$(_lq security)"
    : "${LP_FP:=chrome}"; : "${LP_FLOW:=xtls-rprx-vision}"
    if [[ "${sec}" != "reality" ]]; then
        log_err "这不是 Reality 链接（security=${sec:-空}）。用落地机 links.txt 里 vless:// 开头、带 security=reality 的那一条"
        return 1
    fi
    if [[ ! "${LP_UUID}" =~ ^[0-9a-fA-F-]{8,}$ || -z "${LP_HOST}" || ! "${LP_PORT}" =~ ^[0-9]+$ \
          || -z "${LP_SNI}" || -z "${LP_PBK}" ]]; then
        log_err "链接不完整（缺 UUID / 地址 / 端口 / sni / pbk），整条复制再试"
        return 1
    fi
    # 这些值会原样写进 JSON，挡住引号、反斜杠之类
    local v
    for v in "${LP_HOST}" "${LP_SNI}" "${LP_PBK}" "${LP_SID}" "${LP_FP}" "${LP_FLOW}"; do
        [[ "${v}" =~ ^[A-Za-z0-9._:~-]*$ ]] || { log_err "链接里有不认识的字符：${v}"; return 1; }
    done
}

# 校验并规范化域名清单（去掉 http://、结尾的 /、前面的 www. 和 *.，去重）
landing_clean_domains() {
    local d out=() seen=" "
    for d in $*; do
        d="${d,,}"; d="${d#http://}"; d="${d#https://}"; d="${d%%/*}"; d="${d#\*.}"; d="${d#.}"; d="${d#www.}"
        [[ -z "${d}" ]] && continue
        if [[ ! "${d}" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]; then
            log_err "域名格式不对：${d}"; return 1
        fi
        [[ "${seen}" == *" ${d} "* ]] && continue
        seen+="${d} "; out+=("${d}")
    done
    (( ${#out[@]} > 0 )) || { log_err "域名清单是空的"; return 1; }
    echo "${out[*]}"
}

_land_domains_json() {
    local d out=()
    for d in ${LAND_DOMAINS}; do out+=("\"${d}\""); done
    (IFS=,; printf '%s' "${out[*]}")
}

_land_outbound() {   # _land_outbound 标签 [routing_mark] [出口IP]
    local line
    line="    { \"type\": \"vless\", \"tag\": \"$1\", \"server\": \"${LP_HOST}\", \"server_port\": ${LP_PORT},"
    line+=" \"uuid\": \"${LP_UUID}\", \"flow\": \"${LP_FLOW}\""
    [[ -n "${2:-}" ]] && line+=", \"routing_mark\": $2"
    [[ -n "${3:-}" ]] && line+=", \"inet4_bind_address\": \"$3\""
    line+=", \"tls\": { \"enabled\": true, \"server_name\": \"${LP_SNI}\","
    line+=" \"utls\": { \"enabled\": true, \"fingerprint\": \"${LP_FP}\" },"
    line+=" \"reality\": { \"enabled\": true, \"public_key\": \"${LP_PBK}\", \"short_id\": \"${LP_SID}\" } } }"
    printf ',\n%s' "${line}"
}

# 出站：一个公用的 land（给本机测试端口用）+ 每个用户一个 land-<名字>（带他的流量标记）
landing_json_outbounds() {
    landing_active || return 0
    _land_outbound "land"
    _per_user_outbounds || return 0
    local i mark
    for i in "${!U_NAME[@]}"; do
        mark=""
        [[ "${ENABLE_TRAFFIC_STATS}" == "1" ]] && mark="$(user_mark "${i}")"
        _land_outbound "land-${U_NAME[$i]}" "${mark}" "${U_BIND[$i]}"
    done
}

# 路由规则（每条一行，逗号由调用方拼）：要排在"按用户分出站"前面
landing_json_rules() {
    landing_active || return 0
    local doms i out=()
    doms="$(_land_domains_json)"
    out+=("      { \"domain_suffix\": [ ${doms} ], \"network\": [ \"udp\" ], \"port\": [ 443 ], \"action\": \"reject\" }")
    if _per_user_outbounds; then
        for i in "${!U_NAME[@]}"; do
            out+=("      { \"auth_user\": [ \"${U_NAME[$i]}\" ], \"domain_suffix\": [ ${doms} ], \"outbound\": \"land-${U_NAME[$i]}\" }")
        done
    fi
    out+=("      { \"domain_suffix\": [ ${doms} ], \"outbound\": \"land\" }")
    (IFS=$'\n'; printf '%s' "${out[*]}" | sed '$!s/$/,/')
}

# ---------- user.sh land 的各个操作（只改 landing.conf，生效靠 apply_all）----------
landing_set() {   # landing_set 链接 [名称]
    landing_parse "$1" || exit 1
    LAND_LINK="$1"
    LAND_NAME="${2:-${LAND_NAME:-落地机}}"
    [[ "${LAND_NAME}" =~ ^[^\"\\\$\`]{1,30}$ ]] || { log_err "名称最长 30 字，不能有引号、反斜杠、\$、\`"; exit 1; }
    LAND_ENABLED=1
    _write_landing
    log_ok "落地机已设为 ${LAND_NAME}（${LP_HOST}:${LP_PORT}），${LAND_DOMAINS// /、} 走它"
}

landing_set_domains() {
    local d
    if [[ "${1:-}" == "default" ]]; then
        d="${LAND_DEFAULT_DOMAINS}"
    else
        d="$(landing_clean_domains "$@")" || exit 1
    fi
    LAND_DOMAINS="${d}"
    _write_landing
    local n; n="$(wc -w <<<"${LAND_DOMAINS}")"
    log_ok "走落地的域名（${n// /} 个）：${LAND_DOMAINS}"
}

landing_set_enabled() {
    [[ -n "${LAND_LINK}" ]] || { log_err "还没设落地机：bash user.sh land set 'vless://…' [名称]"; exit 1; }
    LAND_ENABLED="$1"
    _write_landing
    if [[ "$1" == "1" ]]; then log_ok "落地机已启用"; else log_ok "落地机已停用（设置保留，这些域名先照旧从本机出去）"; fi
}

landing_delete() {
    [[ -f "${LANDING_FILE}" ]] || { log_info "本来就没有落地机设置"; return 0; }
    rm -f "${LANDING_FILE}"
    LAND_ENABLED=0; LAND_LINK=""; LAND_OK=0
    log_ok "已删除落地机设置，所有流量照旧从本机出去"
}

landing_show() {
    if [[ -z "${LAND_LINK}" ]]; then
        echo "  没有设落地机。设置： bash user.sh land set 'vless://…' [名称]"
        return 0
    fi
    local st="停用"; landing_active && st="启用"
    [[ "${LAND_OK}" == "1" ]] || st="链接有问题，没生效"
    echo "  落地机：${LAND_NAME}（${LP_HOST:-?}:${LP_PORT:-?}）  状态：${st}"
    echo "  走落地的域名：${LAND_DOMAINS}"
}

# 从本机测试端口走一遍（测试端口只听 127.0.0.1）。先测能不能连上落地机，再测几个域名
landing_test() {
    landing_active || { log_err "落地机没启用"; return 1; }
    local port="${LOCAL_TEST_PORT:-10808}" d code t fail=0
    if timeout 6 bash -c "exec 3<>/dev/tcp/${LP_HOST}/${LP_PORT}" 2>/dev/null; then
        log_ok "能连上落地机 ${LP_HOST}:${LP_PORT}"
    else
        log_err "连不上落地机 ${LP_HOST}:${LP_PORT}（机器关了？端口被墙？防火墙？）"
        return 1
    fi
    for d in ${LAND_DOMAINS}; do
        read -r code t < <(curl -s -m 15 -x "http://127.0.0.1:${port}" -o /dev/null \
            -w '%{http_code} %{time_total}\n' "https://www.${d}/" 2>/dev/null || echo "000 0") || true
        if [[ "${code}" == "000" ]]; then
            read -r code t < <(curl -s -m 15 -x "http://127.0.0.1:${port}" -o /dev/null \
                -w '%{http_code} %{time_total}\n' "https://${d}/" 2>/dev/null || echo "000 0") || true
        fi
        if [[ "${code}" =~ ^[234] ]]; then
            echo "  [✓] ${d}  HTTP ${code}  ${t}s"
        else
            echo "  [✗] ${d}  连不上"; fail=1
        fi
    done
    (( fail == 0 )) && log_ok "经落地机访问正常。去客户端连本机节点，打开这些网站试播" \
                    || log_warn "有的域名连不上：可能这个域名本身没有首页（不影响），或落地机那边有问题"
    return 0
}
