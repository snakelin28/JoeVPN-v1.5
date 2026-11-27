#!/usr/bin/env bash
# lib/common.sh — 通用日志/颜色（被其它 lib 依赖，最先 source）

if [[ -t 1 ]]; then
    C_RST=$'\033[0m'; C_GRN=$'\033[0;32m'; C_RED=$'\033[0;31m'
    C_YEL=$'\033[0;33m'; C_BLU=$'\033[0;34m'
else
    C_RST=''; C_GRN=''; C_RED=''; C_YEL=''; C_BLU=''
fi

log_info() { echo "${C_BLU}[*]${C_RST} $*"; }
log_ok()   { echo "${C_GRN}[✓]${C_RST} $*"; }
log_warn() { echo "${C_YEL}[!]${C_RST} $*"; }
log_err()  { echo "${C_RED}[✗]${C_RST} $*" >&2; }

# 按显示宽度补空格（中文算 2 格），表格对齐用；不依赖终端 locale
_disp_width() {
    local s="$1" b c
    b=$(LC_ALL=C; echo "${#s}")
    c=$(LC_ALL=C.UTF-8; echo "${#s}" 2>/dev/null)
    echo $(( (b + c) / 2 ))
}
_pad()  { local n=$(( $2 - $(_disp_width "$1") )); (( n < 0 )) && n=0; printf '%s%*s' "$1" "${n}" ''; }
_lpad() { local n=$(( $2 - $(_disp_width "$1") )); (( n < 0 )) && n=0; printf '%*s%s' "${n}" '' "$1"; }
