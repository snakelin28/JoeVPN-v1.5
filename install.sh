#!/usr/bin/env bash
# ============================================================
#  JoeVPN Installer v1.5  —  install.sh
#  一键：更新系统 + 装 sing-box + BBR + 转发 + 内存自适应
#         + Hysteria2 + Reality + AnyTLS + systemd + 客户端配置
#         + 可选流媒体 DNS 解锁（v1.4）
#         + 多用户：每人独立节点/订阅链接 + 按用户流量统计（v1.5，用 user.sh / stats.sh 管理）
#  适用：Lightsail / DMIT / 任意 Ubuntu·Debian VPS
#  流媒体优化：Apple TV+ / Netflix / Disney+ / YouTube
# ============================================================
set -Eeuo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF_FILE="${PROJECT_DIR}/config.conf"

# --- 载入库 ---
# shellcheck source=lib/common.sh
source "${PROJECT_DIR}/lib/common.sh"

if [[ ! -f "${CONF_FILE}" ]]; then
    log_err "找不到 config.conf"; exit 1
fi
# shellcheck source=config.conf
source "${CONF_FILE}"

for m in system optimize singbox reality hy2 anytls unlock firewall client subserver users traffic expire landing aiexit; do
    # shellcheck disable=SC1090
    source "${PROJECT_DIR}/lib/${m}.sh"
done

trap 'log_err "在第 ${LINENO} 行出错，安装中断"; exit 1' ERR

main() {
    echo "${C_GRN}"
    echo "   ╔══════════════════════════════════════════╗"
    echo "   ║          JoeVPN Installer  v1.5          ║"
    echo "   ╚══════════════════════════════════════════╝"
    echo "${C_RST}"

    # 1. 环境
    check_root
    detect_os
    detect_arch
    detect_ram
    detect_cloud

    # 先校验 DNS 解锁参数，填错了在装任何东西之前就停下
    prepare_unlock

    # 2. 系统 & 依赖
    update_system
    install_deps
    detect_public_ip

    # 3. sing-box 本体
    install_singbox

    # 4. 凭据 & 证书（留空则自动生成并写回 config.conf）
    gen_reality
    gen_hy2
    gen_anytls      # 复用 Hy2 自签证书，必须在 gen_hy2 之后

    # 4b. 用户列表（机主 + users.conf 里的朋友）
    load_users
    check_user_bind_ips
    log_info "用户: ${#U_NAME[@]} 个（${U_NAME[*]}）"

    # 5. 渲染服务端配置 + 校验
    render_server_config
    check_config

    # 6. 系统优化（BBR / 转发 / QUIC-TCP 缓冲 / 内存自适应 / swap）
    optimize_all

    # 7. 防火墙
    configure_firewall

    # 7b. 按用户流量统计（nftables 计数规则 + 5 分钟一次的收集定时器）
    traffic_apply

    # 8. 启动
    enable_start

    # 9. 客户端配置
    generate_clients

    # 10. 自托管订阅服务（生成链接 + 二维码）
    setup_subscription

    # 10b. 到期自动停用的定时器（v1.5.2，每小时检查一次）
    setup_expire_timer

    # 10c. 每人 AI 出口：每 15 分钟测一次各出口 IP（v1.5.4；没设 AI 出口时定时器什么都不做）
    setup_aicheck_timer

    # 11. 总结 + 提醒 + 订阅二维码
    print_summary
    lightsail_reminder
    print_subscription

    # 12. DNS 解锁自检（只测解锁 DNS 是否应答；完整测试跑 unlock-check.sh）
    if unlock_enabled; then
        echo
        log_info "DNS 解锁自检…"
        unlock_dns_probe || true
        echo "  完整测试（站在 sing-box 里面跑解锁检测）： bash unlock-check.sh"
    fi

    log_ok "全部完成。建议接着跑： bash backup.sh"
}

main "$@"
