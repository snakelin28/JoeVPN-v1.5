#!/usr/bin/env bash
# lib/traffic.sh — 按用户统计流量（v1.5）
#
# 原理：sing-box 把每个用户的流量从各自的 direct 出站发出去，出站带 routing_mark。
# nftables 在出方向按这个标记计数（= 用户上传），同时把标记记到连接跟踪上，
# 回来的包按连接标记计数（= 用户下载）。统计的是 VPS 和外网之间的流量，
# 跟用户实际用掉的流量基本一致（不含代理协议本身的一点开销）。
#
# 计数器每 5 分钟由 systemd 定时器读出并清零，累加进按月的文件：
#   /var/lib/joevpn/traffic/YYYY-MM.tsv   每行：名字 上传字节 下载字节

NFT_TABLE="joevpn"
NFT_FILE="/etc/joevpn/traffic.nft"
TRAFFIC_DIR="/var/lib/joevpn/traffic"
TRAFFIC_LOCK="/run/joevpn-traffic.lock"
TRAFFIC_UNIT="/etc/systemd/system/joevpn-traffic.service"
COLLECT_UNIT="/etc/systemd/system/joevpn-traffic-collect.service"
COLLECT_TIMER="/etc/systemd/system/joevpn-traffic-collect.timer"

traffic_enabled() { [[ "${ENABLE_TRAFFIC_STATS:-1}" == "1" ]]; }

_nft_ok() { command -v nft >/dev/null 2>&1 && nft list tables >/dev/null 2>&1; }

_write_nft_file() {
    local i mark
    mkdir -p "$(dirname "${NFT_FILE}")"
    {
        echo "# JoeVPN 按用户计流量（由 install.sh / user.sh 生成，别手动改）"
        echo "table inet ${NFT_TABLE}"
        echo "delete table inet ${NFT_TABLE}"
        echo "table inet ${NFT_TABLE} {"
        for i in "${!U_NAME[@]}"; do
            echo "    counter up_${U_NAME[$i]} { }"
            echo "    counter down_${U_NAME[$i]} { }"
        done
        echo "    chain out {"
        echo "        type filter hook output priority 0; policy accept;"
        for i in "${!U_NAME[@]}"; do
            mark="$(printf '0x%08x' "$(user_mark "${i}")")"
            # 本机回环（连 VPS 自己的服务）不算：不打连接标记，回包也就不计
            echo "        oifname != \"lo\" meta mark ${mark} ct mark set meta mark counter name \"up_${U_NAME[$i]}\""
        done
        echo "    }"
        echo "    chain in {"
        echo "        type filter hook input priority 0; policy accept;"
        for i in "${!U_NAME[@]}"; do
            mark="$(printf '0x%08x' "$(user_mark "${i}")")"
            echo "        ct mark ${mark} counter name \"down_${U_NAME[$i]}\""
        done
        echo "    }"
        echo "}"
    } > "${NFT_FILE}"
}

# 读出计数器并清零，累加进本月文件。可重复调用（定时器 / 手动 / 改用户前）。
traffic_collect() {
    _nft_ok || return 0
    nft list table inet "${NFT_TABLE}" >/dev/null 2>&1 || return 0
    mkdir -p "${TRAFFIC_DIR}"
    (
        flock -w 30 9 || exit 0
        local month file raw tmp
        month="$(date +%Y-%m)"
        file="${TRAFFIC_DIR}/${month}.tsv"
        # 读 + 清零是同一条命令，中间不会漏数
        raw="$(nft reset counters table inet "${NFT_TABLE}" 2>/dev/null)" || exit 0
        tmp="$(mktemp "${file}.XXXXXX")"
        {
            [[ -f "${file}" ]] && cat "${file}"
            # 解析：counter up_alice { packets N bytes M }
            awk '
                /counter [a-z]+_[a-z0-9_]+/ { for (i = 1; i <= NF; i++) if ($i == "counter") name = $(i + 1) }
                /bytes/ && name != "" {
                    for (i = 1; i <= NF; i++) if ($i == "bytes") b = $(i + 1)
                    dir = substr(name, 1, index(name, "_") - 1); user = substr(name, index(name, "_") + 1)
                    if (dir == "up")   printf "%s %s 0\n", user, b
                    if (dir == "down") printf "%s 0 %s\n", user, b
                    name = ""
                }' <<<"${raw}"
        } | awk 'NF == 3 && $1 !~ /^#/ { up[$1] += $2; dn[$1] += $3 }
                 END { for (u in up) printf "%s %.0f %.0f\n", u, up[u], dn[u] }' \
          | sort > "${tmp}"
        mv -f "${tmp}" "${file}"
    ) 9>"${TRAFFIC_LOCK}"
}

_install_traffic_units() {
    local self="${PROJECT_DIR}/stats.sh"
    cat > "${TRAFFIC_UNIT}" <<EOF
[Unit]
Description=JoeVPN per-user traffic counters (nftables)
After=network.target
Before=sing-box.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$(command -v nft) -f ${NFT_FILE}
ExecStop=/bin/bash ${self} --collect

[Install]
WantedBy=multi-user.target
EOF
    cat > "${COLLECT_UNIT}" <<EOF
[Unit]
Description=JoeVPN collect per-user traffic

[Service]
Type=oneshot
ExecStart=/bin/bash ${self} --collect
EOF
    cat > "${COLLECT_TIMER}" <<EOF
[Unit]
Description=JoeVPN collect per-user traffic every 5 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=5min
AccuracySec=30s

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
    systemctl enable joevpn-traffic.service >/dev/null 2>&1 || true
    systemctl enable --now joevpn-traffic-collect.timer >/dev/null 2>&1 || true
}

# 生成并加载计数规则（先把旧计数收进文件，再换规则，不丢数）
traffic_apply() {
    if ! traffic_enabled; then
        # 关掉统计：撤掉规则和定时器，历史数据保留
        if _nft_ok && nft list table inet "${NFT_TABLE}" >/dev/null 2>&1; then
            traffic_collect
            nft delete table inet "${NFT_TABLE}" 2>/dev/null || true
        fi
        systemctl disable --now joevpn-traffic-collect.timer >/dev/null 2>&1 || true
        systemctl disable joevpn-traffic.service >/dev/null 2>&1 || true
        return 0
    fi
    if ! _nft_ok; then
        log_warn "nftables 不可用，跳过流量统计（apt install -y nftables 后重跑 install.sh）"
        return 0
    fi
    traffic_collect
    _write_nft_file
    if ! nft -f "${NFT_FILE}" 2>/tmp/joevpn_nft.err; then
        log_warn "加载流量统计规则失败，跳过统计（不影响上网）："
        cat /tmp/joevpn_nft.err >&2
        return 0
    fi
    _install_traffic_units
    log_ok "按用户流量统计已开启（${#U_NAME[@]} 个用户，查看： bash stats.sh）"
}

_human_bytes() {
    awk -v b="$1" 'BEGIN {
        split("B KB MB GB TB", u, " "); i = 1
        while (b >= 1024 && i < 5) { b /= 1024; i++ }
        if (i == 1) printf "%d %s", b, u[i]; else printf "%.2f %s", b, u[i] }'
}

# 某月某用户的 上传 下载（字节）
traffic_of() {
    local name="$1" month="${2:-$(date +%Y-%m)}" file
    file="${TRAFFIC_DIR}/${month}.tsv"
    [[ -f "${file}" ]] || { echo "0 0"; return; }
    awk -v u="${name}" '$1 == u { up = $2; dn = $3 } END { printf "%.0f %.0f\n", up, dn }' "${file}"
}

# 打印某月报表
traffic_report() {
    local month="${1:-$(date +%Y-%m)}" file
    file="${TRAFFIC_DIR}/${month}.tsv"
    echo "${C_GRN}========== JoeVPN 流量统计 ${month} ==========${C_RST}"
    if [[ ! -f "${file}" ]]; then
        echo "  这个月还没有数据。"
        local m; m="$(ls "${TRAFFIC_DIR}" 2>/dev/null | sed -n 's/\.tsv$//p' | tr '\n' ' ')"
        [[ -n "${m}" ]] && echo "  有数据的月份：${m}"
        return 0
    fi
    echo "  $(_pad 用户 18)$(_lpad 上传 12)$(_lpad 下载 12)$(_lpad 合计 12)"
    local name up dn tot_up=0 tot_dn=0 known=" "
    # 现有用户按顺序列，已删除但本月有数据的用户排在后面
    for name in "${U_NAME[@]}"; do known+="${name} "; done
    while read -r name up dn; do
        tot_up=$(awk -v a="${tot_up}" -v b="${up}" 'BEGIN{printf "%.0f", a+b}')
        tot_dn=$(awk -v a="${tot_dn}" -v b="${dn}" 'BEGIN{printf "%.0f", a+b}')
        local tag=""; [[ "${known}" == *" ${name} "* ]] || tag="（已删除）"
        echo "  $(_pad "${name}${tag}" 18)$(_lpad "$(_human_bytes "${up}")" 12)$(_lpad "$(_human_bytes "${dn}")" 12)$(_lpad "$(_human_bytes "$(awk -v a="${up}" -v b="${dn}" 'BEGIN{printf "%.0f", a+b}')")" 12)"
    done < <(
        for name in "${U_NAME[@]}"; do traffic_of "${name}" "${month}" | sed "s/^/${name} /"; done
        awk -v k="${known}" 'index(k, " " $1 " ") == 0' "${file}"
    )
    echo "  ------------------------------------------------------"
    echo "  $(_pad 全部 18)$(_lpad "$(_human_bytes "${tot_up}")" 12)$(_lpad "$(_human_bytes "${tot_dn}")" 12)$(_lpad "$(_human_bytes "$(awk -v a="${tot_up}" -v b="${tot_dn}" 'BEGIN{printf "%.0f", a+b}')")" 12)"
    echo
    echo "  说明：统计的是 VPS 和外网之间的流量，最多滞后 5 分钟；每月 1 号自动从 0 开始。"
}
