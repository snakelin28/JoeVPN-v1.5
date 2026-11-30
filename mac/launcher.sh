#!/bin/bash
# JoeVPN 面板 —— Mac 启动器（会被 setup.sh 复制进「JoeVPN 面板.app」，不用直接跑）
#
# 双击 App：
#   1. 面板已经开着 → 直接打开浏览器
#   2. 否则：SSH 密钥登录服务器 → 启动面板 → 建隧道 → 打开 http://127.0.0.1:7070
# 面板闲置 30 分钟自动关，或在页面底部点「关闭面板」，隧道随之自动断开。
# 不在服务器上开任何新端口；Mac 上只保存 SSH 私钥（密码在钥匙串里）。

CONF="${HOME}/.config/joevpn/launcher.conf"
LOG="${HOME}/Library/Logs/joevpn-launcher.log"
TAG="joevpn-panel-tunnel"     # 写在远程命令里，用来认出自己开的隧道

alert() {
    /usr/bin/osascript -e "display dialog \"$1\" buttons {\"好\"} default button 1 with title \"JoeVPN 面板\" with icon caution" >/dev/null 2>&1
}

if [[ ! -f "${CONF}" ]]; then
    alert "还没配置。请在终端里先跑一次 JoeVPN 目录里的 mac/setup.sh。"
    exit 1
fi
# shellcheck source=/dev/null
. "${CONF}"                    # SSH_HOST REMOTE_DIR PANEL_PORT
PORT="${PANEL_PORT:-7070}"
URL="http://127.0.0.1:${PORT}/"

panel_up() { /usr/bin/curl -s -o /dev/null -m 2 "${URL}"; }

if panel_up; then
    /usr/bin/open "${URL}"
    exit 0
fi

# 旧隧道还挂着但面板已经没了：先清掉，免得端口被占
/usr/bin/pkill -f "${TAG}" 2>/dev/null
sleep 0.3

# 重启后 ssh-agent 是空的：从钥匙串把私钥密码载进来（不会弹窗）
/usr/bin/ssh-add --apple-load-keychain >/dev/null 2>&1

mkdir -p "$(dirname "${LOG}")"
{ echo "=== $(date '+%F %T') 启动"; } >>"${LOG}"
# 远程：启动面板，然后一直等到面板退出（闲置超时 / 点了关闭）→ ssh 结束 → 隧道自动断
nohup /usr/bin/ssh -o BatchMode=yes -o ExitOnForwardFailure=yes -o ConnectTimeout=15 \
    -L "${PORT}:127.0.0.1:${PORT}" "${SSH_HOST:-joevpn}" \
    "cd '${REMOTE_DIR}' && bash panel.sh >/dev/null && while systemctl is-active --quiet joevpn-panel; do sleep 10; done # ${TAG}" \
    >>"${LOG}" 2>&1 &
pid=$!

i=0
while (( i < 60 )); do          # 最多等 30 秒
    sleep 0.5
    if panel_up; then
        /usr/bin/open "${URL}"
        exit 0
    fi
    if ! kill -0 "${pid}" 2>/dev/null; then
        break
    fi
    i=$((i + 1))
done

kill "${pid}" 2>/dev/null
msg="$(tail -n 4 "${LOG}" | tr '"' "'" | tr '\n' ' ')"
alert "面板没打开。最后的日志：${msg}

常见原因：服务器连不上、密钥没配好（重跑 mac/setup.sh）、服务器上的目录不对（${REMOTE_DIR}）。完整日志：~/Library/Logs/joevpn-launcher.log"
exit 1
