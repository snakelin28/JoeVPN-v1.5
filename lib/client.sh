#!/usr/bin/env bash
# lib/client.sh — 生成客户端配置（分享链接 / base64 订阅 / Clash YAML）
# v1.5：每个用户一套，放在 clients/<用户名>/；机主那套同时复制一份到 clients/ 根目录（和 v1.4 一样的位置）。

# 给一个用户生成三种文件
#   _gen_client_files <输出目录> <UUID> <Hy2密码> <AnyTLS密码>
_gen_client_files() {
    local outdir="$1" uuid="$2" hy2="$3" any="$4"
    local ip="${PUBLIC_IP}" name="${CLIENT_NAME}"
    mkdir -p "${outdir}"
    chmod 700 "${outdir}"

    # ---- 分享链接 ----
    local vless_link hy2_link
    vless_link="vless://${uuid}@${ip}:${REALITY_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${REALITY_SNI}&fp=chrome&pbk=${REALITY_PUBLIC_KEY}&sid=${REALITY_SHORT_ID}&type=tcp#${name}-Reality"
    # Hy2 密码是 URL-safe（无 +/=），可直接放
    hy2_link="hysteria2://${hy2}@${ip}:${HY2_PORT}?sni=${HY2_SNI}&insecure=1#${name}-Hy2"

    printf '%s\n%s\n' "${vless_link}" "${hy2_link}" > "${outdir}/links.txt"

    # AnyTLS（anytls-go 官方 URI 格式；密码同样是 URL-safe）
    if [[ "${ENABLE_ANYTLS:-0}" == "1" ]]; then
        printf '%s\n' "anytls://${any}@${ip}:${ANYTLS_PORT}/?sni=${ANYTLS_SNI}&insecure=1#${name}-AnyTLS" >> "${outdir}/links.txt"
    fi

    # ---- base64 订阅（小飞机原生格式）----
    base64 -w0 "${outdir}/links.txt" > "${outdir}/sub.txt"

    # ---- Clash.Meta / mihomo YAML（用模板渲染）----
    local tpl="${PROJECT_DIR}/templates/client.yaml"
    local yaml="${outdir}/${name}.yaml"
    # 带 #@anytls 标记的行：启用时去掉标记保留，关闭时整行删掉
    local anytls_filter
    if [[ "${ENABLE_ANYTLS:-0}" == "1" ]]; then
        anytls_filter='s/[[:space:]]*#@anytls$//'
    else
        anytls_filter='/#@anytls$/d'
    fi

    if [[ -f "${tpl}" ]]; then
        sed \
            -e "${anytls_filter}" \
            -e "s|__NAME__|${name}|g" \
            -e "s|__IP__|${ip}|g" \
            -e "s|__REALITY_PORT__|${REALITY_PORT}|g" \
            -e "s|__HY2_PORT__|${HY2_PORT}|g" \
            -e "s|__UUID__|${uuid}|g" \
            -e "s|__REALITY_SNI__|${REALITY_SNI}|g" \
            -e "s|__REALITY_PUBLIC_KEY__|${REALITY_PUBLIC_KEY}|g" \
            -e "s|__REALITY_SHORT_ID__|${REALITY_SHORT_ID}|g" \
            -e "s|__HY2_SNI__|${HY2_SNI}|g" \
            -e "s|__HY2_PASSWORD__|${hy2}|g" \
            -e "s|__ANYTLS_PORT__|${ANYTLS_PORT:-}|g" \
            -e "s|__ANYTLS_PASSWORD__|${any}|g" \
            -e "s|__ANYTLS_SNI__|${ANYTLS_SNI:-}|g" \
            "${tpl}" > "${yaml}"
    fi
}

generate_clients() {
    local base="${PROJECT_DIR}/clients" i keep=" "
    mkdir -p "${base}"
    for i in "${!U_NAME[@]}"; do
        _gen_client_files "${base}/${U_NAME[$i]}" "${U_UUID[$i]}" "${U_HY2[$i]}" "${U_ANY[$i]}"
        keep+="${U_NAME[$i]} "
    done
    # 机主那套复制到 clients/ 根目录（v1.4 的位置，老习惯不变）
    cp -f "${base}/${OWNER_NAME}/links.txt" "${base}/${OWNER_NAME}/sub.txt" \
          "${base}/${OWNER_NAME}/${CLIENT_NAME}.yaml" "${base}/"
    # 已删除用户的旧文件清掉，免得误发
    local d
    for d in "${base}"/*/; do
        [[ -d "${d}" ]] || continue
        d="$(basename "${d}")"
        [[ "${keep}" == *" ${d} "* ]] || rm -rf "${base:?}/${d}"
    done
    log_ok "客户端配置已生成 -> ${base}/（${#U_NAME[@]} 个用户，每人一个子目录）"
}

print_summary() {
    local anytls_line="" n_links
    if [[ "${ENABLE_ANYTLS:-0}" == "1" ]]; then
        anytls_line="
 AnyTLS    : ${ANYTLS_PORT}/TCP   (自签证书, 客户端跳过验证)"
    fi
    n_links="$(grep -c . "${PROJECT_DIR}/clients/links.txt" 2>/dev/null)" || n_links=0
    local stats_line=" 流量统计  : 关闭（ENABLE_TRAFFIC_STATS=0）"
    traffic_enabled && stats_line=" 流量统计  : 开启（bash stats.sh 查看）"
    cat <<EOF

${C_GRN}================ JoeVPN 部署完成 ================${C_RST}
 服务器 IP : ${PUBLIC_IP}
 Reality   : ${REALITY_PORT}/TCP   SNI=${REALITY_SNI}
 Hysteria2 : ${HY2_PORT}/UDP    (${HY2_BANDWIDTH_MODE})${anytls_line}
$(print_unlock_summary)
 用户      : ${#U_NAME[@]} 个（${U_NAME[*]}）  管理： bash user.sh
${stats_line}
 内存档位  : ${RAM_TIER:-?} (${RAM_MB:-?}MB)

 机主（${OWNER_NAME}）的客户端文件（在 ${PROJECT_DIR}/clients/）:
   • links.txt        ${n_links} 条分享链接（手机小飞机粘这个）
   • sub.txt          base64 订阅串
   • ${CLIENT_NAME}.yaml   Clash.Meta / mihomo 配置
   其他用户的在 clients/<用户名>/ 里，发给朋友用： bash user.sh show <用户名>

 分享链接（${OWNER_NAME}）:
$(sed 's/^/   /' "${PROJECT_DIR}/clients/links.txt")
${C_GRN}===============================================${C_RST}
EOF
}
