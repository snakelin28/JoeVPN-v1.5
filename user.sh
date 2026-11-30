#!/usr/bin/env bash
# ============================================================
#  JoeVPN v1.5.4  —  user.sh  多用户管理
#
#  bash user.sh list                          列出所有用户 + 状态 + 本月流量
#  bash user.sh add  <名字> [出口IP] [到期日]  加一个朋友（自动生成他自己的节点和订阅链接）
#  bash user.sh show <名字>                   打印他的订阅链接 + 二维码（发给他）
#  bash user.sh off  <名字>                   停用（凭据保留，马上连不上；订阅链接 404）
#  bash user.sh on   <名字>                   重新启用（不用重新导入）
#  bash user.sh expire <名字> <YYYY-MM-DD|->   设到期日（用到这天为止，之后自动停用；- = 不限期）
#  bash user.sh del  <名字>                   删除（他的节点和链接马上失效）
#  bash user.sh reset <名字>                  换一套新凭据（链接泄露时用，旧的马上失效）
#  bash user.sh ip   <名字> [出口IP]           改他的出口 IP（不填 = 恢复默认）
#  bash user.sh land                         落地机（指定域名经另一台 VPS 出去），看 land help
#  bash user.sh ai                           每人固定的 AI 出口（锁定，防 IP 跳动），看 ai help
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
for m in system singbox reality hy2 anytls unlock client subserver users traffic expire landing aiexit; do
    # shellcheck disable=SC1090
    source "${PROJECT_DIR}/lib/${m}.sh"
done

usage() {
    sed -n '5,17p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,2\}//'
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
    setup_subscription keep            # v1.5.2：不再顺手把关掉的订阅服务打开
    setup_expire_timer
    setup_aicheck_timer
    # hk-relay-test.sh 的临时备份已经过时（配置刚重新生成过），留着的话 undo 会恢复出旧配置
    rm -f /etc/sing-box/config.json.before-hk
}

land_usage() {
    cat <<'EOF'
  bash user.sh land                          看落地机设置
  bash user.sh land set '<vless链接>' [名称]   添加 / 更换落地机（链接用落地机 links.txt 第一条，务必加单引号）
  bash user.sh land domains <域名…>           改走落地的域名（含子域名），例：viu.tv mytvsuper.com
  bash user.sh land domains default          恢复默认清单（香港电视台）
  bash user.sh land off | on                 暂停 / 恢复（设置保留）
  bash user.sh land del                      删除落地机
  bash user.sh land test                     从本机测一遍（能不能连上落地机、各域名能不能打开）
EOF
}

ai_usage() {
    cat <<'AIEOF'
  bash user.sh ai                                 看 AI 出口和每人的分配
  bash user.sh ai add <编号> local [名称]           本机主 IP 当出口（例：ai add la local 洛杉矶）
  bash user.sh ai add <编号> <本机IP> [名称]        本机额外的 IPv4（要先挂到网卡上）
  bash user.sh ai add <编号> '<vless链接>' [名称]   另一台 JoeVPN 机器（links.txt 第一条，务必加单引号）
  bash user.sh ai set <名字> <编号>                给他分配出口（分配后锁定）
  bash user.sh ai set <名字> <编号> --force        改已锁定的人的出口（他的 AI IP 会变）
  bash user.sh ai unset <名字> --force             取消分配（AI 改回跟着他的默认出口）
  bash user.sh ai check [编号]                     经出口测一次 IP；变了就暂停用它的人的 AI
  bash user.sh ai accept <编号>                    出口 IP 变了、确认没问题：记下新 IP 并恢复
  bash user.sh ai replace <编号> <新地址> [--force] 换出口地址（有人在用要 --force；换完先暂停，IP 一样才自动恢复）
  bash user.sh ai udp <名字> on|off               WebRTC / UDP 是否也走他的 AI 出口（默认 on）
  bash user.sh ai rename <编号> <名称>             改显示名称
  bash user.sh ai del <编号>                       删除出口（有人在用时不能删）
  bash user.sh ai domains <域名…> | default        改走 AI 出口的域名（含子域名）
AIEOF
}

# user.sh ai …
ai_cmd() {
    local sub="${1:-show}" force=0 a args=()
    shift || true
    for a in "$@"; do
        if [[ "${a}" == "--force" ]]; then force=1; else args+=("${a}"); fi
    done
    AI_UNCHANGED=0
    case "${sub}" in
        show)   ai_show ;;
        dump)   ai_dump ;;
        add)    [[ -n "${args[1]:-}" ]] || { ai_usage; exit 1; }
                ai_add "${args[0]}" "${args[1]}" "${args[*]:2}"
                apply_all
                log_info "经新出口测一次 IP，记下来锁定…"
                ai_check "${args[0]}" ;;
        del|rm|delete)
                [[ -n "${args[0]:-}" ]] || { ai_usage; exit 1; }
                ai_del "${args[0]}"; apply_all ;;
        replace)
                [[ -n "${args[1]:-}" ]] || { ai_usage; exit 1; }
                ai_replace "${args[0]}" "${args[1]}" "${force}"
                local was_used; was_used="$(_ai_users_of "${args[0]}")"
                _ai_exit_idx "${args[0]}"
                if [[ -n "${was_used}" ]]; then
                    AIX_HOLD[AXI]="1"; AIX_SEEN[AXI]=""   # 先暂停，测到的 IP 和锁定的一样才恢复
                else
                    AIX_IP[AXI]=""; AIX_HOLD[AXI]="0"     # 没人用：直接记新 IP
                fi
                _write_ai
                apply_all
                AI_QUIET_SAME=1 ai_check "${args[0]}"
                _ai_exit_idx "${args[0]}"
                if [[ -n "${was_used}" && "${AIX_HOLD[$AXI]}" == "1" && "${AIX_SEEN[$AXI]}" == "${AIX_IP[$AXI]}" ]]; then
                    AIX_HOLD[AXI]="0"; _write_ai
                    log_ok "新地址测到的 IP 和锁定的一样（${AIX_IP[$AXI]}），恢复 ${was_used// /、} 的 AI"
                    apply_all
                elif [[ -n "${was_used}" ]]; then
                    log_warn "${was_used// /、} 的 AI 先暂停着。新 IP 确认没问题： bash user.sh ai accept ${args[0]}"
                fi ;;
        rename) [[ -n "${args[1]:-}" ]] || { ai_usage; exit 1; }
                ai_rename "${args[0]}" "${args[*]:1}" ;;
        set)    [[ -n "${args[1]:-}" ]] || { ai_usage; exit 1; }
                ai_assign "${args[0]}" "${args[1]}" "${force}"
                (( AI_UNCHANGED )) || apply_all ;;
        unset)  [[ -n "${args[0]:-}" ]] || { ai_usage; exit 1; }
                ai_assign "${args[0]}" - "${force}"
                (( AI_UNCHANGED )) || apply_all ;;
        udp)    [[ -n "${args[1]:-}" ]] || { ai_usage; exit 1; }
                ai_set_udp "${args[0]}" "${args[1]}"
                (( AI_UNCHANGED )) || apply_all ;;
        check)  ai_check "${args[0]:-}"
                (( AI_NEED_APPLY == 0 )) || apply_all ;;
        auto-check)
                # 定时器每 15 分钟调一次：没有出口 / IP 都没变就什么都不动
                ai_has_exits || exit 0
                ai_check
                (( AI_NEED_APPLY == 0 )) || apply_all ;;
        accept) [[ -n "${args[0]:-}" ]] || { ai_usage; exit 1; }
                _ai_exit_idx "${args[0]}" || { log_err "没有出口 ${args[0]}"; exit 1; }
                log_info "先经出口重新测一次 IP…"
                ai_check "${args[0]}"
                _ai_exit_idx "${args[0]}"
                if [[ "${AIX_CHECKED[$AXI]}" == *测不到 ]]; then
                    log_err "现在测不到 ${args[0]} 的 IP，没法确认。等出口恢复再试"; exit 1
                fi
                ai_accept "${args[0]}"
                (( AI_UNCHANGED )) || apply_all ;;
        domains)
                [[ -n "${args[0]:-}" ]] || { ai_usage; exit 1; }
                ai_set_domains "${args[@]}"; apply_all ;;
        *)      ai_usage ;;
    esac
    return 0
}

# 打印一个用户的订阅链接 + 二维码 + 裸链接
show_user() {
    local idx="$1" name="${U_NAME[$1]}" dir url
    dir="${PROJECT_DIR}/clients/${name}"
    [[ -f "${dir}/links.txt" ]] || { log_err "还没生成 ${name} 的客户端文件，先跑 bash user.sh list 或重跑 install.sh"; exit 1; }
    echo "${C_GRN}================ ${name} 的订阅 ================${C_RST}"
    if ! user_active "${idx}"; then
        log_warn "${name} 现在是停用状态，下面的链接暂时用不了（订阅 404、节点连不上）。启用： bash user.sh on ${name}"
    fi
    [[ -n "${U_EXPIRE[$idx]}" ]] && echo "  到期日： ${U_EXPIRE[$idx]}（含当天）"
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
    local ax; ax="$(ai_user_exit "${name}")"
    if [[ -n "${ax}" ]] && _ai_exit_idx "${ax}"; then
        echo "  AI 出口 ： 🔒 ${AIX_NAME[$AXI]}（${ax}${AIX_IP[$AXI]:+，${AIX_IP[$AXI]}}）$([[ "${AIX_HOLD[$AXI]}" == 1 ]] && echo "  已暂停：IP 变了")"
    fi
    echo "${C_YEL}  只发给 ${name} 本人。链接泄露了就： bash user.sh reset ${name}${C_RST}"
}

list_users() {
    traffic_collect
    local month i up dn
    month="$(date +%Y-%m)"
    echo "${C_GRN}================ JoeVPN 用户（${#U_NAME[@]} 个）================${C_RST}"
    echo "  $(_pad 用户 18)$(_pad 状态 8)$(_pad 到期日 13)$(_pad "出口 IP" 18)$(_pad "AI 出口" 12)本月流量（${month}）"
    for i in "${!U_NAME[@]}"; do
        read -r up dn < <(traffic_of "${U_NAME[$i]}" "${month}")
        local who="${U_NAME[$i]}" st exp; (( i == 0 )) && who+="（机主）"
        if user_active "${i}"; then st="启用"; else st="停用"; fi
        exp="${U_EXPIRE[$i]:-—}"
        local ax; ax="$(ai_user_exit "${U_NAME[$i]}")"
        if [[ -n "${ax}" ]]; then
            if _ai_exit_idx "${ax}" && [[ "${AIX_HOLD[$AXI]}" != 1 ]]; then ax="🔒${ax}"; else ax="⏸${ax}"; fi
        fi
        echo "  $(_pad "${who}" 18)$(_pad "${st}" 8)$(_pad "${exp}" 13)$(_pad "${U_BIND[$i]:-默认}" 18)$(_pad "${ax:-—}" 12)$(_human_bytes "$(awk -v a="${up}" -v b="${dn}" 'BEGIN{printf "%.0f", a+b}')")"
    done
    traffic_enabled || echo "  （流量统计已关闭：ENABLE_TRAFFIC_STATS=0）"
    if [[ -n "${LAND_LINK}" ]]; then echo; landing_show; fi
    if ai_has_exits; then echo; ai_show; fi
    echo
    echo "  看某人的订阅链接： bash user.sh show <名字>     详细流量： bash stats.sh"
}

# 改用户的命令串行执行：面板、命令行、到期定时器同时动 users.conf 会互相覆盖
_lock() {
    exec 9>/run/joevpn-user.lock
    flock -w 300 9 || { log_err "另一个 user.sh 正在运行，等它结束再试"; exit 1; }
}

main() {
    check_root
    local cmd="${1:-list}" name="${2:-}" ip="${3:-}"
    case "${cmd}" in
        add|del|rm|delete|reset|ip|on|off|enable|disable|expire|expire-check|apply) _lock ;;
        land) [[ "${2:-show}" =~ ^(show|test|help|-h)$ ]] || _lock ;;
        ai)   [[ "${2:-show}" =~ ^(show|dump|help|-h)$ ]] || _lock ;;
    esac
    load_users
    load_landing
    load_ai
    case "${cmd}" in
        list|ls)
            list_users ;;
        add)
            [[ -n "${name}" ]] || usage
            # 后两个参数（都可省）按格式认：像日期的是到期日，像 IP 的是出口 IP
            local a bind="" exp=""
            for a in "${3:-}" "${4:-}"; do
                [[ -z "${a}" ]] && continue
                if [[ "${a}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then exp="${a}"; else bind="${a}"; fi
            done
            user_add "${name}" "${bind}" "${exp}"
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
            ai_forget_user "${name}"       # v1.5.4：他的 AI 出口分配一起清掉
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
        on|enable)
            [[ -n "${name}" ]] || usage
            user_set_state "${name}" on
            apply_all ;;
        off|disable)
            [[ -n "${name}" ]] || usage
            user_set_state "${name}" off
            apply_all ;;
        expire)
            [[ -n "${name}" && -n "${3:-}" ]] || usage
            user_set_expire "${name}" "$3"
            apply_all ;;
        expire-check)
            # 定时器每小时调一次；没人到期就什么都不动
            if users_expire_due; then
                apply_all
            fi ;;
        land)
            case "${2:-show}" in
                show)    landing_show ;;
                set)     [[ -n "${3:-}" ]] || { land_usage; exit 1; }
                         landing_set "$3" "${4:-}"; apply_all ;;
                domains) [[ -n "${3:-}" ]] || { land_usage; exit 1; }
                         landing_set_domains "${@:3}"; apply_all ;;
                on)      landing_set_enabled 1; apply_all ;;
                off)     landing_set_enabled 0; apply_all ;;
                del|rm|delete) landing_delete; apply_all ;;
                test)    landing_test ;;
                *)       land_usage ;;
            esac ;;
        ai)
            ai_cmd "${@:2}" ;;
        apply)
            apply_all ;;
        -h|--help|help|*)
            usage ;;
    esac
}

main "$@"
