#!/usr/bin/env bash
# ============================================================
#  JoeVPN v1.5.4  —  panel.sh  网页管理面板（加/删/停用朋友、到期日、二维码、流量）
#
#  bash panel.sh          启动（闲置 30 分钟自动关）
#  bash panel.sh stop     关闭
#
#  Mac 上跑过 mac/setup.sh 的话，直接双击「JoeVPN 面板」App 就行，不用管下面这些。
#  面板只监听 127.0.0.1，不开新端口。手动的话在 Mac 上这样登录，再用浏览器打开：
#    ssh -L 7070:127.0.0.1:7070 -p SSH端口 root@服务器IP
#  然后浏览器打开 http://127.0.0.1:7070
# ============================================================
set -Eeuo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF_FILE="${PROJECT_DIR}/config.conf"
source "${PROJECT_DIR}/lib/common.sh"
[[ -f "${CONF_FILE}" ]] || { log_err "找不到 config.conf"; exit 1; }
# shellcheck source=config.conf
source "${CONF_FILE}"
source "${PROJECT_DIR}/lib/system.sh"   # check_root
check_root

UNIT="joevpn-panel"
PORT="${PANEL_PORT:-7070}"

if [[ "${1:-}" == "stop" ]]; then
    systemctl stop "${UNIT}" 2>/dev/null || true
    log_ok "面板已关闭"
    exit 0
fi

command -v python3 >/dev/null 2>&1 || { log_err "没有 python3：apt install -y python3"; exit 1; }
command -v qrencode >/dev/null 2>&1 || log_warn "没有 qrencode，面板里不显示二维码：apt install -y qrencode"
[[ "${BLOCK_PRIVATE:-1}" == "1" ]] || log_warn "BLOCK_PRIVATE=0：代理用户也能连到 127.0.0.1 上的面板，建议改回 1 并重跑 install.sh"

# 已经开着就先关掉再开（端口不冲突、拿到最新代码）
systemctl stop "${UNIT}" 2>/dev/null || true
systemctl reset-failed "${UNIT}" 2>/dev/null || true

# 用 systemd 跑在后台：SSH 断开（比如加朋友时 sing-box 重启把连接带断）面板也不会被杀，
# 正在执行的 user.sh 不会被打断。
systemd-run --quiet --unit="${UNIT}" --collect \
    --property=WorkingDirectory="${PROJECT_DIR}" \
    "$(command -v python3)" -I "${PROJECT_DIR}/panel.py" --dir "${PROJECT_DIR}" --port "${PORT}"

sleep 1
if ! systemctl is-active --quiet "${UNIT}"; then
    log_err "面板没起来，看日志： journalctl -u ${UNIT} -n 30 --no-pager"
    exit 1
fi

cat <<EOF

${C_GRN}JoeVPN 面板已启动${C_RST}（只监听 127.0.0.1:${PORT}，闲置 30 分钟自动关）

  1. 这次 SSH 登录如果带了 -L ${PORT}:127.0.0.1:${PORT}，现在直接在 Mac 浏览器打开：
       http://127.0.0.1:${PORT}
  2. 没带的话，在 Mac 上另开一个终端窗口：
       ssh -N -L ${PORT}:127.0.0.1:${PORT} -p SSH端口 root@服务器IP
     输完密码窗口会停住不动（正常），再打开上面的地址。

  用完关闭： bash panel.sh stop（或点页面底部「关闭面板」）
  以后想双击打开：在 Mac 上跑一次 bash mac/setup.sh，会生成「JoeVPN 面板」App
EOF
