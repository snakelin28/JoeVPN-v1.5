#!/usr/bin/env bash
# lib/expire.sh — 到期自动停用的定时器（v1.5.2）
# 每小时（和开机后 2 分钟）跑一次 user.sh expire-check：
# 有人过了到期日就停用并重载 sing-box；没人到期什么都不做，不会重启任何东西。

EXPIRE_SERVICE="/etc/systemd/system/joevpn-expire.service"
EXPIRE_TIMER="/etc/systemd/system/joevpn-expire.timer"

setup_expire_timer() {
    local svc tmr changed=0
    svc="[Unit]
Description=JoeVPN: stop users past their expiry date
After=network-online.target sing-box.service

[Service]
Type=oneshot
ExecStart=/bin/bash ${PROJECT_DIR}/user.sh expire-check
"
    tmr="[Unit]
Description=JoeVPN: hourly expiry check

[Timer]
OnBootSec=2min
OnCalendar=hourly
Persistent=true

[Install]
WantedBy=timers.target
"
    # 内容没变就不写，免得每次都 daemon-reload
    [[ "$(cat "${EXPIRE_SERVICE}" 2>/dev/null)" == "${svc%$'\n'}" ]] || { printf '%s' "${svc}" > "${EXPIRE_SERVICE}"; changed=1; }
    [[ "$(cat "${EXPIRE_TIMER}" 2>/dev/null)" == "${tmr%$'\n'}" ]]   || { printf '%s' "${tmr}" > "${EXPIRE_TIMER}"; changed=1; }
    (( changed )) && systemctl daemon-reload
    systemctl is-enabled --quiet joevpn-expire.timer 2>/dev/null && systemctl is-active --quiet joevpn-expire.timer 2>/dev/null \
        || systemctl enable --now joevpn-expire.timer >/dev/null 2>&1 || log_warn "到期定时器没开起来：systemctl status joevpn-expire.timer"
}
