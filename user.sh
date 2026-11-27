#!/usr/bin/env bash
# ============================================================
#  JoeVPN v1.5  —  user.sh  多用户管理
#
#  bash user.sh list                 列出所有用户 + 本月流量
#  bash user.sh add  <名字> [出口IP]  加一个朋友（自动生成他自己的节点和订阅链接）
#  bash user.sh show <名字>          打印他的订阅链接 + 二维码（发给他）
#  bash user.sh del  <名字>          删除（他的节点和链接马上失效）
#  bash user.sh reset <名字>         换一套新凭据（链接泄露时用，旧的马上失效）
#  bash user.sh ip   <名字> [出口IP]  改他的出口 IP（不填 = 恢复默认）
#
#  名字：小写字母开头，可用小写字母/数字/下划线，最长 16 位（例：alice、bob2）
#  Lightsail 等 ubuntu 用户登录的，前面加 sudo
# ============================================================
set -Eeuo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF_FILE="${PROJECT_DIR}/config.conf"
source "${PROJECT_DIR}/lib/common.sh"
[[ -f "${CONF_FILE}" ]] || { log_err "找不到 config.conf"; exit 1; }
# shellcheck source=config.conf
source "${CONF_FILE}"
for m in system singbox reality hy2 anytls unlock client subserver users traffic; do
    # shellcheck disable=SC1090
    source "${PROJECT_DIR}/lib/${m}.sh"
done

usage() {
    sed -n '5,13p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,2\}//'
    exit 1
}

# 改完用户后让配置生效：重新渲染 → 校验 → 重启 → 客户端文件 → 订阅 → 流量规则
apply_all() {
    [[ -n "${UUID}" && -n "${HY2_PASSWORD}" ]] || {
        log_err "这台机器还没装过（config.conf 里没有凭据）。先跑 bash install.sh"; exit 1; }
    prepare_unlock >/dev/null
    detect_public_ip >/dev/null
    gen_anytls >/dev/null              # 只做版本检查和默认值，凭据已存在不会重新生成
    check_user_bind_ips
    traffic_collect                    # 先把旧计数收进文件，再换配置，不丢数
    render_server_config
    check_config
    traffic_apply                      # 计数规则要在 sing-box 重启前就位
    log_info "重启 sing-box（所有人会断开一两秒，客户端会自动重连）"
    enable_start
    generate_clients
    setup_subscription
}

# 打印一个用户的订阅链接 + 二维码 + 裸链接
show_user() {
    local idx="$1" name="${U_NAME[$1]}" dir url
    dir="${PROJECT_DIR}/clients/${name}"
    [[ -f "${dir}/links.txt" ]] || { log_err "还没生成 ${name} 的客户端文件，先跑 bash user.sh list 或重跑 install.sh"; exit 1; }
    echo "${C_GRN}================ ${name} 的订阅 ================${C_RST}"
    if [[ "${ENABLE_SUB_SERVER:-1}" == "1" && -f "${dir}/subscribe.txt" ]]; then
        url="$(sed -n 1p "${dir}/subscribe.txt")"
        echo "  订阅链接（Clash / 小飞机，带分流）："
        echo "  ${url}"
        if command -v qrencode >/dev/null 2>&1; then
            echo; qrencode -t ANSIUTF8 "${url}"
        fi
        echo "  备用（base64）： $(sed -n 2p "${dir}/subscribe.txt")"
        if ! systemctl is-active --quiet joevpn-sub; then
            log_warn "订阅服务现在是关着的，朋友导入前先开： systemctl start joevpn-sub"
        fi
    else
        echo "  （订阅服务没开，直接把下面的链接发给他）"
    fi
    echo
    echo "  分享链接（扫不了码时，逐条复制到客户端）："
    sed 's/^/  /' "${dir}/links.txt"
    echo
    echo "  文件位置： ${dir}/"
    if [[ -n "${U_BIND[$idx]}" ]]; then
        echo "  出口 IP ： ${U_BIND[$idx]}"
    fi
    echo "${C_YEL}  只发给 ${name} 本人。链接泄露了就： bash user.sh reset ${name}${C_RST}"
}

list_users() {
    traffic_collect
    local month i up dn
    month="$(date +%Y-%m)"
    echo "${C_GRN}================ JoeVPN 用户（${#U_NAME[@]} 个）================${C_RST}"
    echo "  $(_pad 用户 18)$(_pad "出口 IP" 18)本月流量（${month}）"
    for i in "${!U_NAME[@]}"; do
        read -r up dn < <(traffic_of "${U_NAME[$i]}" "${month}")
        local who="${U_NAME[$i]}"; (( i == 0 )) && who+="（机主）"
        echo "  $(_pad "${who}" 18)$(_pad "${U_BIND[$i]:-默认}" 18)$(_human_bytes "$(awk -v a="${up}" -v b="${dn}" 'BEGIN{printf "%.0f", a+b}')")"
    done
    traffic_enabled || echo "  （流量统计已关闭：ENABLE_TRAFFIC_STATS=0）"
    echo
    echo "  看某人的订阅链接： bash user.sh show <名字>     详细流量： bash stats.sh"
}

main() {
    check_root
    local cmd="${1:-list}" name="${2:-}" ip="${3:-}"
    load_users
    case "${cmd}" in
        list|ls)
            list_users ;;
        add)
            [[ -n "${name}" ]] || usage
            user_add "${name}" "${ip}"
            apply_all
            echo
            show_user "$(user_index "${name}")" ;;
        show)
            [[ -n "${name}" ]] || usage
            local idx; idx="$(user_index "${name}")" || { log_err "没有用户 ${name}"; exit 1; }
            detect_public_ip >/dev/null
            show_user "${idx}" ;;
        del|rm|delete)
            [[ -n "${name}" ]] || usage
            user_del "${name}"
            apply_all ;;
        reset)
            [[ -n "${name}" ]] || usage
            user_reset "${name}"
            apply_all
            echo
            show_user "$(user_index "${name}")" ;;
        ip)
            [[ -n "${name}" ]] || usage
            user_set_ip "${name}" "${ip}"
            apply_all ;;
        apply)
            apply_all ;;
        -h|--help|help|*)
            usage ;;
    esac
}

main "$@"
