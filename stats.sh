#!/usr/bin/env bash
# ============================================================
#  JoeVPN v1.5  —  stats.sh  按用户看流量
#
#  bash stats.sh              本月
#  bash stats.sh 2026-11      指定月份
#  bash stats.sh --collect    （给定时器用）把计数收进文件，不打印
# ============================================================
set -Eeuo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF_FILE="${PROJECT_DIR}/config.conf"
source "${PROJECT_DIR}/lib/common.sh"
source "${CONF_FILE}"
source "${PROJECT_DIR}/lib/system.sh"
source "${PROJECT_DIR}/lib/unlock.sh"      # 提供 _is_ipv4
source "${PROJECT_DIR}/lib/users.sh"
source "${PROJECT_DIR}/lib/traffic.sh"

check_root
arg="${1:-}"

if [[ "${arg}" == "--collect" ]]; then
    traffic_collect
    exit 0
fi

if [[ -n "${arg}" && ! "${arg}" =~ ^[0-9]{4}-[0-9]{2}$ ]]; then
    log_err "月份格式是 YYYY-MM，例： bash stats.sh 2026-11"
    exit 1
fi

load_users
traffic_enabled || log_warn "流量统计已关闭（config.conf 里 ENABLE_TRAFFIC_STATS=0），下面只有以前的数据"
traffic_collect
traffic_report "${arg:-$(date +%Y-%m)}"
