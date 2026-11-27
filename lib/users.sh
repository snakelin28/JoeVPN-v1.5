#!/usr/bin/env bash
# lib/users.sh — 多用户（v1.5）
#
# 机主（OWNER_NAME，默认 joe）的凭据仍然放在 config.conf（UUID / HY2_PASSWORD / ...），
# 所以从 v1.4 升级上来，机主原来的节点和订阅链接都不变。
# 朋友的凭据放在项目目录的 users.conf，每人一行，由 user.sh 维护，不要手动改格式：
#   名字  编号  UUID  Hy2密码  AnyTLS密码  订阅路径  出口IP(没有就写 -)
#
# 每个用户在 sing-box 里有自己的 direct 出站（打上 routing_mark），
# lib/traffic.sh 用 nftables 按这个标记分别计流量。

USERS_FILE="${PROJECT_DIR}/users.conf"
TRAFFIC_MARK_BASE=$((0x4a560000))     # 各用户的流量标记 = 基数 + 编号（机主编号 1）

: "${OWNER_NAME:=joe}"
: "${OWNER_BIND_IP:=}"
: "${ENABLE_TRAFFIC_STATS:=1}"

_valid_user_name() { [[ "$1" =~ ^[a-z][a-z0-9_]{0,15}$ ]]; }

_rand_pass()  { openssl rand -base64 24 | tr '+/' '-_' | tr -d '='; }
_rand_token() { openssl rand -hex 16; }
_new_uuid()   { cat /proc/sys/kernel/random/uuid; }

# 本机网卡上有没有这个 IPv4（出口 IP 必须先挂到系统上，sing-box 才能从它发出去）
_ip_on_host() {
    if command -v ip >/dev/null 2>&1; then
        ip -4 -o addr show 2>/dev/null | awk '{split($4,a,"/"); print a[1]}' | grep -qxF "$1"
    else
        hostname -I 2>/dev/null | tr ' ' '\n' | grep -qxF "$1"
    fi
}

# 把用户读进数组。下标 0 永远是机主。
#   U_NAME U_ID U_UUID U_HY2 U_ANY U_TOKEN U_BIND
load_users() {
    U_NAME=("${OWNER_NAME}"); U_ID=(1); U_UUID=("${UUID}"); U_HY2=("${HY2_PASSWORD}")
    U_ANY=("${ANYTLS_PASSWORD:-}"); U_TOKEN=("${SUB_TOKEN:-}"); U_BIND=("${OWNER_BIND_IP}")

    if ! _valid_user_name "${OWNER_NAME}"; then
        log_err "OWNER_NAME 只能用小写字母开头、小写字母/数字/下划线，最长 16 位: ${OWNER_NAME}"
        exit 1
    fi

    [[ -f "${USERS_FILE}" ]] || return 0
    local name id uuid hy2 any token bind extra lineno=0 seen=" ${OWNER_NAME} "
    while read -r name id uuid hy2 any token bind extra; do
        lineno=$((lineno + 1))
        [[ -z "${name}" || "${name}" == \#* ]] && continue
        if ! _valid_user_name "${name}" || ! [[ "${id}" =~ ^[0-9]+$ ]] || (( id < 2 )) \
           || [[ -z "${uuid}" || -z "${hy2}" || -z "${any}" || -z "${token}" || -n "${extra}" ]]; then
            log_err "users.conf 第 ${lineno} 行格式不对：${name} …（用 user.sh 管理用户，别手动改）"
            exit 1
        fi
        if [[ "${seen}" == *" ${name} "* ]]; then
            log_err "users.conf 里用户名重复（或和机主 OWNER_NAME 同名）: ${name}"
            exit 1
        fi
        seen+="${name} "
        [[ "${bind:--}" == "-" ]] && bind=""
        U_NAME+=("${name}"); U_ID+=("${id}"); U_UUID+=("${uuid}"); U_HY2+=("${hy2}")
        U_ANY+=("${any}"); U_TOKEN+=("${token}"); U_BIND+=("${bind}")
    done < "${USERS_FILE}"
}

# 校验各用户的出口 IP（填了就必须是本机网卡上的 IPv4）
check_user_bind_ips() {
    local i ip
    for i in "${!U_NAME[@]}"; do
        ip="${U_BIND[$i]}"
        [[ -n "${ip}" ]] || continue
        if ! _is_ipv4 "${ip}"; then
            log_err "用户 ${U_NAME[$i]} 的出口 IP 不是有效 IPv4: ${ip}"
            exit 1
        fi
        if ! _ip_on_host "${ip}"; then
            log_err "用户 ${U_NAME[$i]} 的出口 IP ${ip} 不在本机网卡上。先把这个 IP 挂到系统里（ip -4 addr 能看到），再重跑"
            exit 1
        fi
    done
}

user_index() {   # 名字 → 下标；没有返回 1
    local i
    for i in "${!U_NAME[@]}"; do
        [[ "${U_NAME[$i]}" == "$1" ]] && { echo "${i}"; return 0; }
    done
    return 1
}

user_count() { echo "${#U_NAME[@]}"; }

# 是否给每个用户单独建出站（要统计流量，或有人指定了出口 IP）
_per_user_outbounds() {
    [[ "${ENABLE_TRAFFIC_STATS}" == "1" ]] && return 0
    local ip
    for ip in "${U_BIND[@]}"; do [[ -n "${ip}" ]] && return 0; done
    return 1
}

user_mark() { echo $(( TRAFFIC_MARK_BASE + U_ID[$1] )); }

# ---------- 渲染 sing-box 配置用的 JSON 片段 ----------
# 各协议的 users 数组（每个元素一行，逗号分隔）
users_json_hy2() {
    local i out=()
    for i in "${!U_NAME[@]}"; do
        out+=("        { \"name\": \"${U_NAME[$i]}\", \"password\": \"${U_HY2[$i]}\" }")
    done
    (IFS=$'\n'; printf '%s' "${out[*]}" | sed '$!s/$/,/')
}
users_json_vless() {
    local i out=()
    for i in "${!U_NAME[@]}"; do
        out+=("        { \"name\": \"${U_NAME[$i]}\", \"uuid\": \"${U_UUID[$i]}\", \"flow\": \"xtls-rprx-vision\" }")
    done
    (IFS=$'\n'; printf '%s' "${out[*]}" | sed '$!s/$/,/')
}
users_json_anytls() {
    local i out=()
    for i in "${!U_NAME[@]}"; do
        out+=("        { \"name\": \"${U_NAME[$i]}\", \"password\": \"${U_ANY[$i]}\" }")
    done
    (IFS=$'\n'; printf '%s' "${out[*]}" | sed '$!s/$/,/')
}

# 每用户一个 direct 出站（前面带逗号，接在默认 direct 后面）
users_json_outbounds() {
    _per_user_outbounds || return 0
    local i line
    for i in "${!U_NAME[@]}"; do
        line="    { \"type\": \"direct\", \"tag\": \"out-${U_NAME[$i]}\""
        [[ "${ENABLE_TRAFFIC_STATS}" == "1" ]] && line+=", \"routing_mark\": $(user_mark "${i}")"
        [[ -n "${U_BIND[$i]}" ]] && line+=", \"inet4_bind_address\": \"${U_BIND[$i]}\""
        line+=" }"
        printf ',\n%s' "${line}"
    done
}

# 路由规则：按登录的用户名送到各自的出站（每条前面带逗号或不带，由调用方处理）
users_json_route_rules() {
    _per_user_outbounds || return 0
    local i out=()
    for i in "${!U_NAME[@]}"; do
        out+=("      { \"auth_user\": [ \"${U_NAME[$i]}\" ], \"outbound\": \"out-${U_NAME[$i]}\" }")
    done
    (IFS=$'\n'; printf '%s' "${out[*]}" | sed '$!s/$/,/')
}

# ---------- 增删改（只改 users.conf，生效靠 apply_all）----------
_write_users_file() {   # 把下标 1.. 写回 users.conf（机主不写）
    local tmp i
    tmp="$(mktemp "${USERS_FILE}.XXXXXX")"
    {
        echo "# JoeVPN 用户列表（v1.5）——由 user.sh 维护，含凭据，别外传、别传 GitHub"
        echo "# 名字 编号 UUID Hy2密码 AnyTLS密码 订阅路径 出口IP"
        for i in "${!U_NAME[@]}"; do
            (( i == 0 )) && continue
            echo "${U_NAME[$i]} ${U_ID[$i]} ${U_UUID[$i]} ${U_HY2[$i]} ${U_ANY[$i]} ${U_TOKEN[$i]} ${U_BIND[$i]:--}"
        done
    } > "${tmp}"
    chmod 600 "${tmp}"
    mv -f "${tmp}" "${USERS_FILE}"
}

user_add() {
    local name="$1" bind="${2:-}" i next=1
    if ! _valid_user_name "${name}"; then
        log_err "用户名只能用小写字母开头、小写字母/数字/下划线，最长 16 位（例：alice、bob2）"
        exit 1
    fi
    if user_index "${name}" >/dev/null; then
        log_err "用户 ${name} 已存在（想换凭据用： bash user.sh reset ${name}）"
        exit 1
    fi
    for i in "${U_ID[@]}"; do (( i >= next )) && next=$((i + 1)); done
    U_NAME+=("${name}"); U_ID+=("${next}"); U_UUID+=("$(_new_uuid)"); U_HY2+=("$(_rand_pass)")
    U_ANY+=("$(_rand_pass)"); U_TOKEN+=("$(_rand_token)"); U_BIND+=("${bind}")
    check_user_bind_ips
    _write_users_file
    log_ok "已添加用户 ${name}"
}

user_del() {
    local name="$1" idx i
    if [[ "${name}" == "${OWNER_NAME}" ]]; then
        log_err "机主 ${OWNER_NAME} 不能删除"; exit 1
    fi
    idx="$(user_index "${name}")" || { log_err "没有用户 ${name}"; exit 1; }
    local n=() d=() u=() h=() a=() t=() b=()
    for i in "${!U_NAME[@]}"; do
        (( i == idx )) && continue
        n+=("${U_NAME[$i]}"); d+=("${U_ID[$i]}"); u+=("${U_UUID[$i]}"); h+=("${U_HY2[$i]}")
        a+=("${U_ANY[$i]}"); t+=("${U_TOKEN[$i]}"); b+=("${U_BIND[$i]}")
    done
    U_NAME=("${n[@]}"); U_ID=("${d[@]}"); U_UUID=("${u[@]}"); U_HY2=("${h[@]}")
    U_ANY=("${a[@]}"); U_TOKEN=("${t[@]}"); U_BIND=("${b[@]}")
    _write_users_file
    log_ok "已删除用户 ${name}（他的订阅链接和节点马上失效）"
}

# 换一套新凭据（链接泄露时用）；机主的凭据在 config.conf 里，一起改
user_reset() {
    local name="$1" idx
    idx="$(user_index "${name}")" || { log_err "没有用户 ${name}"; exit 1; }
    U_UUID[idx]="$(_new_uuid)"; U_HY2[idx]="$(_rand_pass)"
    U_ANY[idx]="$(_rand_pass)"; U_TOKEN[idx]="$(_rand_token)"
    if (( idx == 0 )); then
        UUID="${U_UUID[0]}"; HY2_PASSWORD="${U_HY2[0]}"
        ANYTLS_PASSWORD="${U_ANY[0]}"; SUB_TOKEN="${U_TOKEN[0]}"
        save_conf_value UUID "${UUID}"
        save_conf_value HY2_PASSWORD "${HY2_PASSWORD}"
        save_conf_value ANYTLS_PASSWORD "${ANYTLS_PASSWORD}"
        save_conf_value SUB_TOKEN "${SUB_TOKEN}"
    else
        _write_users_file
    fi
    log_ok "已给 ${name} 换了新凭据和新订阅链接（旧的马上失效，需要重新导入）"
}

user_set_ip() {
    local name="$1" bind="${2:-}" idx
    idx="$(user_index "${name}")" || { log_err "没有用户 ${name}"; exit 1; }
    U_BIND[idx]="${bind}"
    check_user_bind_ips
    if (( idx == 0 )); then
        OWNER_BIND_IP="${bind}"
        save_conf_value OWNER_BIND_IP "${bind}"
    else
        _write_users_file
    fi
    log_ok "${name} 的出口 IP：${bind:-默认（本机主 IP）}"
}

# 机主凭据刚生成时（首次安装）同步进数组
sync_owner_creds() {
    U_UUID[0]="${UUID}"; U_HY2[0]="${HY2_PASSWORD}"
    U_ANY[0]="${ANYTLS_PASSWORD:-}"; U_TOKEN[0]="${SUB_TOKEN:-}"; U_BIND[0]="${OWNER_BIND_IP}"
}
