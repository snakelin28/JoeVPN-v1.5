#!/usr/bin/env bash
# lib/subserver.sh — 自托管订阅服务
# 在 SUB_PORT 上用极简 HTTP 服务挂 clients/ 目录，随机长路径防扫描。
# 生成一条 YAML 订阅链接 + 终端二维码。

SUB_SERVICE="/etc/systemd/system/joevpn-sub.service"
SUB_ROOT="/var/lib/joevpn-sub"          # 对外暴露的根目录（只放订阅文件）

# 生成/复用随机路径（32 hex），写回 config.conf 以便换 VPS 复用同一路径
_ensure_sub_token() {
    if [[ -z "${SUB_TOKEN:-}" ]]; then
        SUB_TOKEN="$(openssl rand -hex 16)"     # 32 字符
        save_conf_value SUB_TOKEN "${SUB_TOKEN}"
        log_info "生成订阅随机路径: ${SUB_TOKEN}"
    fi
}

# 把订阅文件放到随机子目录，只暴露这些目录（别人不知道路径就访问不到）
# v1.5：每个用户一个随机路径，里面只有他自己的那套节点
_publish_files() {
    local i dir src
    # 清掉旧目录（删掉的用户、换过的路径），只保留当前这些
    rm -rf "${SUB_ROOT}"
    mkdir -p "${SUB_ROOT}"
    # 关键：根目录放空 index.html。否则 python http.server 会对
    # http://IP:6060/ 返回目录列表，直接把随机路径暴露给端口扫描者。
    : > "${SUB_ROOT}/index.html"
    for i in "${!U_NAME[@]}"; do
        [[ -n "${U_TOKEN[$i]}" ]] || continue
        dir="${SUB_ROOT}/${U_TOKEN[$i]}"
        src="${PROJECT_DIR}/clients/${U_NAME[$i]}"
        printf '%s\n%s\n' "$(sub_url_of "${i}")" "$(sub_url_b64_of "${i}")" > "${src}/subscribe.txt"
        # v1.5.2：停用的用户不发布（链接返回 404），重新启用后同一条链接恢复
        user_active "${i}" || continue
        mkdir -p "${dir}"
        : > "${dir}/index.html"
        # YAML（带分流规则，主用）+ base64 的 sub.txt（小飞机对 YAML 解析不全时的备用）
        cp -f "${src}/${CLIENT_NAME}.yaml" "${dir}/${CLIENT_NAME}.yaml"
        cp -f "${src}/sub.txt"             "${dir}/sub.txt"
    done
    find "${SUB_ROOT}" -type d -exec chmod 755 {} +
    find "${SUB_ROOT}" -type f -exec chmod 644 {} +
}

sub_url_of()     { echo "http://${PUBLIC_IP}:${SUB_PORT}/${U_TOKEN[$1]}/${CLIENT_NAME}.yaml"; }
sub_url_b64_of() { echo "http://${PUBLIC_IP}:${SUB_PORT}/${U_TOKEN[$1]}/sub.txt"; }

# _install_sub_service [keep]
#   不带参数（install.sh）：写服务文件、设开机自启并（重新）启动
#   keep（user.sh 改用户时）：v1.5.2 起不动开关——关着的保持关着、开着的保持开着。
#     以前每次加/删人都会把订阅服务重新打开（还设成开机自启），现在不会了。
#     文件是现读的，开着的服务不用重启就能拿到新订阅。
_install_sub_service() {
    local mode="${1:-}" was_active=0
    systemctl is-active --quiet joevpn-sub 2>/dev/null && was_active=1
    if [[ "${mode}" == "keep" && -f "${SUB_SERVICE}" ]]; then
        (( was_active )) && SUB_STATE_MSG="订阅服务开着（导入完记得关）" || SUB_STATE_MSG="订阅服务关着（朋友要导入时再开）"
        return 0
    fi
    # 用 python3 内置 http.server 挂 SUB_ROOT。绑 0.0.0.0:SUB_PORT。
    cat > "${SUB_SERVICE}" <<EOF
[Unit]
Description=JoeVPN subscription server
After=network.target

[Service]
Type=simple
ExecStart=$(command -v python3) -m http.server ${SUB_PORT} --directory ${SUB_ROOT} --bind 0.0.0.0
Restart=on-failure
RestartSec=5
# 不用 root 跑对外服务：临时低权限用户 + 系统只读
DynamicUser=yes
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable joevpn-sub >/dev/null 2>&1
    systemctl restart joevpn-sub
    sleep 1
}

# 主入口：install.sh 调用（不带参数）；user.sh 改用户时调用 setup_subscription keep
setup_subscription() {
    [[ "${ENABLE_SUB_SERVER:-1}" == "1" ]] || return 0
    local mode="${1:-}"
    SUB_STATE_MSG=""

    _ensure_sub_token
    sync_owner_creds          # 首次安装时机主的订阅路径刚生成，同步进用户列表
    _publish_files
    if [[ "${mode}" == "keep" && -f "${SUB_SERVICE}" ]]; then
        _install_sub_service keep
        SUB_URL="$(sub_url_of 0)"; SUB_URL_B64="$(sub_url_b64_of 0)"
        cp -f "${PROJECT_DIR}/clients/${OWNER_NAME}/subscribe.txt" "${PROJECT_DIR}/clients/subscribe.txt"
        log_ok "订阅文件已更新；${SUB_STATE_MSG}"
        return 0
    fi
    log_info "配置自托管订阅服务 (端口 ${SUB_PORT})…"
    _install_sub_service

    SUB_URL="$(sub_url_of 0)"
    SUB_URL_B64="$(sub_url_b64_of 0)"
    cp -f "${PROJECT_DIR}/clients/${OWNER_NAME}/subscribe.txt" "${PROJECT_DIR}/clients/subscribe.txt"

    if systemctl is-active --quiet joevpn-sub; then
        log_ok "订阅服务运行中"
    else
        log_warn "订阅服务未起，查看： journalctl -u joevpn-sub -n 20 --no-pager"
    fi

    # ufw 放行订阅端口（Lightsail/AWS 控制台仍需手动开）
    if command -v ufw >/dev/null 2>&1; then
        ufw allow "${SUB_PORT}/tcp" >/dev/null 2>&1 || true
    fi
}

# 打印订阅链接 + 二维码（install.sh 结尾调用）
print_subscription() {
    [[ "${ENABLE_SUB_SERVER:-1}" == "1" ]] || return 0
    [[ -n "${SUB_URL:-}" ]] || return 0

    echo
    echo "${C_GRN}================ 订阅链接（YAML，带分流）================${C_RST}"
    echo "  ${SUB_URL}"
    echo "${C_GRN}=======================================================${C_RST}"

    if command -v qrencode >/dev/null 2>&1; then
        echo
        echo "  扫码导入（小飞机/Clash 扫下面二维码添加订阅）："
        echo
        qrencode -t ANSIUTF8 "${SUB_URL}"
    else
        echo "  (未装 qrencode，无法出二维码；已在依赖里安装，若缺请手动: apt install -y qrencode)"
    fi

    echo
    echo "  备用（base64 订阅，小飞机里若缺节点就改用这条，手动粘贴添加）："
    echo "  ${SUB_URL_B64}"
    if (( ${#U_NAME[@]} > 1 )); then
        echo
        echo "  以上是机主（${OWNER_NAME}）的。其他用户：${U_NAME[*]:1}"
        echo "  看某个人的订阅链接 + 二维码（发给他）： bash user.sh show <用户名>"
    fi

    local aws_line="" stop_hint="systemctl stop joevpn-sub"
    if [[ "${IS_AWS:-0}" == "1" ]]; then
        aws_line="
  • Lightsail 控制台防火墙还需放行 TCP ${SUB_PORT}（订阅端口）。"
        stop_hint="sudo systemctl stop joevpn-sub，或在 Lightsail 控制台删掉 TCP ${SUB_PORT} 规则"
    fi
    cat <<EOF

${C_YEL}提醒：${C_RST}${aws_line}
  • 换 VPS / 公网 IP 变了，订阅链接会变，需重新导入一次。
  • 此链接含你的节点凭据，别外传、别贴公开处（每人一条，只发给本人）。
  • 所有设备导入完后，建议关掉订阅服务：${stop_hint}
    要再导入时： systemctl start joevpn-sub
EOF
}
