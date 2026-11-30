#!/bin/bash
# ============================================================
#  JoeVPN v1.5.2  —  mac/setup.sh  在你的 Mac 上跑一次（不是在服务器上）
#
#  做的事：
#   1. 生成一把专用 SSH 密钥 ~/.ssh/joevpn_ed25519（会让你设一个密钥密码）
#   2. 密钥密码存进 macOS 钥匙串，以后不用再输
#   3. 在 ~/.ssh/config 里加一个别名 joevpn（以后 ssh joevpn 就能登录）
#   4. 把公钥装到服务器（这一步要输一次服务器的 root 密码）
#   5. 测试密钥登录
#   6. 生成「JoeVPN 面板.app」到 ~/Applications，可以拖进程序坞
#   7. （可选）关掉服务器的密码登录，只留密钥
#
#  可以重复跑：已有的密钥会复用，App 会重新生成。
#  用法：在终端里  bash mac/setup.sh
# ============================================================
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
KEY="${HOME}/.ssh/joevpn_ed25519"
CONF_DIR="${HOME}/.config/joevpn"
CONF="${CONF_DIR}/launcher.conf"
APP="${HOME}/Applications/JoeVPN 面板.app"
SSH_CFG="${HOME}/.ssh/config"
ALIAS="joevpn"

B=$'\033[1;34m'; G=$'\033[0;32m'; Y=$'\033[0;33m'; R=$'\033[0;31m'; N=$'\033[0m'
step() { echo; echo "${B}▶ $*${N}"; }
ok()   { echo "${G}[✓]${N} $*"; }
warn() { echo "${Y}[!]${N} $*"; }
die()  { echo "${R}[✗]${N} $*" >&2; exit 1; }

[[ "$(uname)" == "Darwin" ]] || die "这个脚本在 Mac 上跑（你现在是在 $(uname)，可能是登录在服务器里了）"
[[ -f "${HERE}/launcher.sh" ]] || die "找不到 ${HERE}/launcher.sh，请在解压出来的 JoeVPN 目录里运行"

# ---------- 0. 服务器信息 ----------
SERVER_IP="" SSH_PORT="22" REMOTE_DIR="/root/JoeVPN-v1.5-main" PANEL_PORT="7070"
# shellcheck source=/dev/null
[[ -f "${CONF}" ]] && . "${CONF}"          # 重跑时把上次填的当默认值

step "服务器信息（直接回车 = 用方括号里的值）"
read -r -p "  服务器 IP [${SERVER_IP}]: " a; SERVER_IP="${a:-${SERVER_IP}}"
[[ "${SERVER_IP}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "IP 格式不对：${SERVER_IP}"
read -r -p "  SSH 端口（KiwiVM 主页上能看到）[${SSH_PORT}]: " a; SSH_PORT="${a:-${SSH_PORT}}"
[[ "${SSH_PORT}" =~ ^[0-9]+$ ]] || die "端口格式不对：${SSH_PORT}"
read -r -p "  服务器上 JoeVPN 的目录 [${REMOTE_DIR}]: " a; REMOTE_DIR="${a:-${REMOTE_DIR}}"

mkdir -p "${CONF_DIR}"
cat > "${CONF}" <<EOF
# JoeVPN 面板启动器配置（mac/setup.sh 生成）
SERVER_IP="${SERVER_IP}"
SSH_PORT="${SSH_PORT}"
SSH_HOST="${ALIAS}"
REMOTE_DIR="${REMOTE_DIR}"
PANEL_PORT="${PANEL_PORT}"
EOF
chmod 600 "${CONF}"

# ---------- 1. 密钥 ----------
step "1/7 SSH 密钥"
mkdir -p "${HOME}/.ssh"; chmod 700 "${HOME}/.ssh"
if [[ -f "${KEY}" ]]; then
    ok "已有 ${KEY}，直接用"
else
    echo "  接下来会让你设一个【密钥密码】（输入时不显示）。"
    echo "  它保护的是 Mac 上这把私钥：Mac 丢了，别人没这个密码也用不了。"
    echo "  只需要记住一次，马上会存进钥匙串。建议存一份到密码管理器。"
    ssh-keygen -t ed25519 -a 64 -C "joevpn-$(scutil --get LocalHostName 2>/dev/null || hostname)" -f "${KEY}" \
        || die "生成密钥失败"
    ok "已生成 ${KEY}"
fi
chmod 600 "${KEY}"

# ---------- 2. 钥匙串 ----------
step "2/7 把密钥密码存进钥匙串"
ssh-add --apple-use-keychain "${KEY}" || die "ssh-add 失败（密钥密码输错了？重跑一次）"
ok "已存进钥匙串，以后不用再输"

# ---------- 3. ~/.ssh/config ----------
step "3/7 写 ~/.ssh/config（别名 ${ALIAS}）"
touch "${SSH_CFG}"; chmod 600 "${SSH_CFG}"
block="# >>> joevpn (mac/setup.sh 管理，别手动改这一段) >>>
Host ${ALIAS}
    HostName ${SERVER_IP}
    Port ${SSH_PORT}
    User root
    IdentityFile ${KEY}
    IdentitiesOnly yes
    UseKeychain yes
    AddKeysToAgent yes
    ServerAliveInterval 30
    ServerAliveCountMax 3
# <<< joevpn <<<"
# 去掉旧的那一段，再把新的放在文件最前面（ssh 对同一项取第一次匹配到的值）
rest="$(awk '/^# >>> joevpn /{skip=1} !skip{print} /^# <<< joevpn <<</{skip=0}' "${SSH_CFG}")"
printf '%s\n\n%s\n' "${block}" "${rest}" > "${SSH_CFG}.tmp" && mv "${SSH_CFG}.tmp" "${SSH_CFG}"
chmod 600 "${SSH_CFG}"
ok "以后在终端里 ssh ${ALIAS} 就能登录服务器"

# ---------- 4. 公钥装到服务器 ----------
step "4/7 把公钥装到服务器"
pub="$(cat "${KEY}.pub")"
if ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new "${ALIAS}" true 2>/dev/null; then
    ok "服务器已经认这把密钥了，跳过"
else
    echo "  下面要输一次服务器的 root 密码（输入时不显示）。"
    echo "  第一次连这台服务器可能会问 fingerprint，输 yes。"
    ssh -o PubkeyAuthentication=no -o PreferredAuthentications=password,keyboard-interactive \
        -o StrictHostKeyChecking=accept-new "${ALIAS}" \
        "umask 077; mkdir -p ~/.ssh; touch ~/.ssh/authorized_keys; grep -qxF '${pub}' ~/.ssh/authorized_keys || echo '${pub}' >> ~/.ssh/authorized_keys" \
        || die "装公钥失败（密码错了？端口不对？）。服务器如果已经关了密码登录，要先在 KiwiVM 后台把公钥加进 /root/.ssh/authorized_keys"
    ok "公钥已装好"
fi

# ---------- 5. 测试 ----------
step "5/7 测试密钥登录"
if ! out="$(ssh -o BatchMode=yes -o ConnectTimeout=10 "${ALIAS}" "test -f '${REMOTE_DIR}/panel.py' && echo PANEL_OK || echo NO_PANEL" 2>&1)"; then
    die "密钥登录失败：${out}"
fi
ok "密钥登录成功，不需要密码"
if [[ "${out}" != *PANEL_OK* ]]; then
    warn "服务器上 ${REMOTE_DIR}/panel.py 不存在。先把 v1.5.2 的文件传上去（见 README），App 才能打开面板"
fi

# ---------- 6. 生成 App ----------
step "6/7 生成「JoeVPN 面板.app」"
mkdir -p "${HOME}/Applications"
rm -rf "${APP}"
mkdir -p "${APP}/Contents/MacOS" "${APP}/Contents/Resources"
cp "${HERE}/launcher.sh" "${APP}/Contents/MacOS/JoeVPN"
chmod 755 "${APP}/Contents/MacOS/JoeVPN"
icon_line=""
if [[ -f "${HERE}/icon-1024.png" ]] && command -v iconutil >/dev/null 2>&1; then
    iset="$(mktemp -d)/JoeVPN.iconset"; mkdir -p "${iset}"
    for s in 16 32 128 256 512; do
        sips -z "${s}" "${s}" "${HERE}/icon-1024.png" --out "${iset}/icon_${s}x${s}.png" >/dev/null 2>&1
        d=$((s * 2))
        sips -z "${d}" "${d}" "${HERE}/icon-1024.png" --out "${iset}/icon_${s}x${s}@2x.png" >/dev/null 2>&1
    done
    if iconutil -c icns "${iset}" -o "${APP}/Contents/Resources/JoeVPN.icns" 2>/dev/null; then
        icon_line="<key>CFBundleIconFile</key><string>JoeVPN</string>"
    fi
fi
cat > "${APP}/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>JoeVPN 面板</string>
  <key>CFBundleDisplayName</key><string>JoeVPN 面板</string>
  <key>CFBundleIdentifier</key><string>local.joevpn.panel</string>
  <key>CFBundleVersion</key><string>1.5.2</string>
  <key>CFBundleShortVersionString</key><string>1.5.2</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleExecutable</key><string>JoeVPN</string>
  ${icon_line}
  <key>LSUIElement</key><true/>
</dict></plist>
EOF
# 本机生成的 App 没有"来自互联网"标记，双击就能开；保险起见清一下
xattr -cr "${APP}" 2>/dev/null || true
touch "${APP}"
ok "已生成：${APP}"
echo "  在 Finder 里打开「前往 → 个人 → 应用程序」，把它拖到程序坞。"

# ---------- 7. 关密码登录（可选）----------
step "7/7 关掉服务器的密码登录（推荐）"
echo "  现在服务器还允许用 root 密码登录，扫描器每天都在猜。密钥已经测通，可以关掉了。"
echo "  关了以后：只有这台 Mac（带这把密钥）能登录。被锁在外面可以用 KiwiVM 后台的 Root shell 恢复。"
read -r -p "  现在关掉密码登录？(y/N) " a
if [[ "${a}" == "y" || "${a}" == "Y" ]]; then
    if ssh -o BatchMode=yes "${ALIAS}" "test -f '${REMOTE_DIR}/ssh-harden.sh'"; then
        ssh -o BatchMode=yes "${ALIAS}" "bash '${REMOTE_DIR}/ssh-harden.sh' --yes" || warn "没关成功，看上面的输出"
        echo
        if ssh -o BatchMode=yes -o ConnectTimeout=10 "${ALIAS}" true; then
            ok "关掉后再测一次：密钥登录仍然正常"
        else
            warn "关掉后密钥测试失败！别关现有窗口，用 KiwiVM 的 Root shell 跑： bash ${REMOTE_DIR}/ssh-harden.sh undo"
        fi
    else
        warn "服务器上没有 ${REMOTE_DIR}/ssh-harden.sh，先把 v1.5.2 的文件传上去，再在服务器上跑： bash ssh-harden.sh"
    fi
else
    echo "  跳过。以后想关：ssh ${ALIAS}，然后 cd ${REMOTE_DIR} && bash ssh-harden.sh"
fi

echo
ok "全部完成。双击「JoeVPN 面板」就能打开管理面板。"
