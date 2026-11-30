#!/usr/bin/env bash
# ============================================================
#  JoeVPN v1.5.2  —  ssh-harden.sh  关掉 SSH 密码登录，只允许密钥
#
#  bash ssh-harden.sh          检查 → 确认 → 关密码登录
#  bash ssh-harden.sh --yes    不再问（Mac 上的 mac/setup.sh 测通密钥后会这样调用）
#  bash ssh-harden.sh undo     恢复密码登录
#  bash ssh-harden.sh status   看现在的设置
#
#  先决条件：已经能用密钥登录（mac/setup.sh 会帮你配好并测试）。
#  万一把自己锁在外面：KiwiVM 后台 → Root shell / 控制台 登进去，跑 bash ssh-harden.sh undo
# ============================================================
set -Eeuo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${PROJECT_DIR}/lib/common.sh"

DROPIN_DIR="/etc/ssh/sshd_config.d"
# 00- 开头：sshd 对同一项取第一次出现的值，排在 50-cloud-init.conf 之类前面才生效
DROPIN="${DROPIN_DIR}/00-joevpn-harden.conf"

[[ ${EUID} -eq 0 ]] || { log_err "请用 root 运行（ubuntu 用户前面加 sudo）"; exit 1; }
command -v sshd >/dev/null 2>&1 || { log_err "找不到 sshd"; exit 1; }

reload_sshd() {
    systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null \
        || systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || true
}

effective() {   # 打印 sshd 实际生效的三项
    sshd -T 2>/dev/null | grep -Ei '^(passwordauthentication|kbdinteractiveauthentication|permitrootlogin) ' || true
}

case "${1:-}" in
    status)
        effective
        [[ -f "${DROPIN}" ]] && echo "（${DROPIN} 存在）" || echo "（没有 ${DROPIN}）"
        exit 0 ;;
    undo)
        rm -f "${DROPIN}"
        sshd -t
        reload_sshd
        log_ok "已恢复成系统原来的设置（密码登录是否开启取决于系统默认）："
        effective
        exit 0 ;;
    ""|--yes) ;;
    *)
        sed -n '4,9p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,2\}//'; exit 1 ;;
esac

# 1. 必须已经有公钥，否则关了密码就进不来了
keys_of() {   # 文件里有几把公钥（没有文件 = 0）
    local c=0
    [[ -f "$1" ]] && c="$(grep -Ec '^(ssh-(ed25519|rsa)|ecdsa-sha2-|sk-)' "$1" || true)"
    echo "${c:-0}"
}
n="$(keys_of /root/.ssh/authorized_keys)"
if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
    home="$(getent passwd "${SUDO_USER}" | cut -d: -f6)"
    n=$(( n + $(keys_of "${home}/.ssh/authorized_keys") ))
fi
if (( n == 0 )); then
    log_err "authorized_keys 里没有任何公钥。先在 Mac 上跑 mac/setup.sh 配好密钥登录，再来关密码。"
    exit 1
fi
log_info "找到 ${n} 把已授权的公钥"

# 2. sshd_config 要引入 sshd_config.d（Debian 11+/Ubuntu 22.04+ 默认都有）
if ! grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config; then
    log_err "/etc/ssh/sshd_config 里没有 Include /etc/ssh/sshd_config.d/*.conf，这个脚本不适用，没做任何改动"
    exit 1
fi

if [[ "${1:-}" != "--yes" ]]; then
    echo
    log_warn "关掉密码登录后，只有带私钥的电脑能登录 root。"
    echo "  请确认：你已经在【另一个终端窗口】里用密钥登录成功过（ssh joevpn 不要密码就能进）。"
    read -r -p "  确认关闭密码登录？(y/N) " ans
    [[ "${ans}" == "y" || "${ans}" == "Y" ]] || { log_info "已取消，没做任何改动"; exit 0; }
fi

# 3. 写配置 → 校验 → 重载（已登录的会话不受影响）
mkdir -p "${DROPIN_DIR}"
cat > "${DROPIN}" <<'EOF'
# JoeVPN ssh-harden.sh 写入。恢复密码登录： bash ssh-harden.sh undo（或删掉本文件后 systemctl reload ssh）
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
EOF
chmod 644 "${DROPIN}"
if ! sshd -t 2>/tmp/joevpn-sshd-t.log; then
    rm -f "${DROPIN}"
    log_err "sshd 配置校验没通过，已撤回，没做任何改动："
    cat /tmp/joevpn-sshd-t.log >&2
    exit 1
fi
reload_sshd

now="$(effective)"
if grep -qi '^passwordauthentication no' <<<"${now}"; then
    log_ok "密码登录已关闭，现在只能用密钥登录。当前生效："
    sed 's/^/    /' <<<"${now}"
    echo
    echo "  现在这个会话不会断。保险起见：开一个新窗口 ssh joevpn 试一下，能进再关掉这个窗口。"
    echo "  恢复密码登录： bash ${PROJECT_DIR}/ssh-harden.sh undo"
    echo "  被锁在外面：KiwiVM 后台的 Root shell / 控制台登录后跑上面那条 undo"
else
    log_warn "写好了，但 sshd 报告的设置不是预期的，请检查："
    echo "${now}"
fi
