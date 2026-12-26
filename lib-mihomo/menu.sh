#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# 菜单：结构对齐 singbox-manager，控制器只调度，不承载业务逻辑。

menu_banner() {
  clear 2>/dev/null || true
  printf '========================================================\n'
  printf '  %s  |  mihomo 服务端\n' "${PROJECT_NAME}"
  printf '========================================================\n'
  local ver
  if [ -x "${MIHOMO_BIN}" ]; then
    ver="$("${MIHOMO_BIN}" -v 2>/dev/null | head -n1 || printf 'unknown')"
  else
    ver="未安装"
  fi
  print_kv "内核" "${ver}"
  print_kv "节点" "$(node_count 2>/dev/null || printf 0) 个"
  print_kv "服务" "$(service_status_text 2>/dev/null || printf '未知')"
  echo
}

menu_main() {
  local choice
  MMB_IN_MENU=1
  while :; do
    menu_banner
    printf '  %-2s %s\n' "1" "安装内核 / 依赖"
    printf '  %-2s %s\n' "2" "协议与端口（新增节点）"
    printf '  %-2s %s\n' "3" "已配置节点 / 查看"
    printf '  %-2s %s\n' "4" "编辑节点 / 轮换密钥 / 删除"
    printf '  %-2s %s\n' "5" "生成配置并应用"
    printf '  %-2s %s\n' "6" "查看分享链接"
    printf '  %-2s %s\n' "7" "Argo 隧道 / 回源 CDN / 证书"
    printf '  %-2s %s\n' "8" "全局设置（UUID / 密码 / 调优 / DNS）"
    printf '  %-2s %s\n' "9" "Sub-Store 上报"
    printf '  %-2s %s\n' "10" "服务 / 日志 / 状态"
    printf '  %-2s %s\n' "0" "退出"
    echo
    ask_default "选择" "3" choice
    case "${choice}" in
    1) run_locked install_all || true ;;
    2) run_locked node_add_interactive || true ;;
    3) node_show || true; pause_menu || true ;;
    4) menu_node_manage || true ;;
    5) run_locked node_apply || true; pause_menu || true ;;
    6) link_show || true; pause_menu || true ;;
    7) menu_network || true ;;
    8) menu_global || true ;;
    9) menu_substore || true ;;
    10) menu_service || true ;;
    0) MMB_IN_MENU=0; return 0 ;;
    *) print_err "无效选择。" ;;
    esac
  done
}

menu_node_manage() {
  local choice proto
  print_title "节点管理"
  node_list || return 0
  ask_default "输入协议名（回车返回）" "" proto
  [ -n "${proto}" ] || return 0
  if ! proto="$(proto_alias "${proto}")"; then
    print_err "未知协议：${proto}"
    return 1
  fi
  echo "  1) 编辑端口 / SNI / 路径"
  echo "  2) 轮换密钥"
  echo "  3) 删除节点"
  ask_default "选择" "1" choice
  case "${choice}" in
  1) node_edit_field "${proto}" ;;
  2) run_locked node_rotate "${proto}" ;;
  3) run_locked node_remove_cmd "${proto}" ;;
  *) print_err "无效选择。" ;;
  esac
  return 0
}

menu_network() {
  local choice v host
  print_title "Argo 隧道 / 回源 CDN / 证书"
  echo "  1) 安装 cloudflared"
  echo "  2) 配置 Argo（token / quick）"
  echo "  3) Argo 传输（ws / xhttp / both 同端口双开）"
  echo "  4) 启动 / 重启 Argo"
  echo "  5) 停止 / 查看状态 / 日志"
  echo "  6) CDN 回源：回源域名 / 回源端口 / CF 优选域名 / 对外端口"
  echo "  7) CDN 回源传输（ws / xhttp / both 同端口双开）"
  echo "  8) CDN 回源证书（自签 / 上传）"
  echo "  9) 查看 / 生成 TLS 证书"
  echo " 10) 设置服务端地址（server_ip）"
  echo "  0) 返回"
  ask_default "选择" "0" choice
  case "${choice}" in
  1) argo_install_binary ;;
  2) argo_configure ;;
  3)
    ask_default "Argo 传输（ws / xhttp / both）" "$(manager_env_or_setting "argo_transport" "ws")" v
    case "${v}" in
    ws | xhttp | both) set_setting "argo_transport" "${v}" ;;
    *) print_err "只支持 ws / xhttp。" ;;
    esac
    ;;
  4) argo_start ;;
  5) argo_status; argo_logs 20 ;;
  6)
    ask_default "回源域名（证书与 SNI 用它，留空清除）" "$(get_setting "cdn_origin_host" "")" v
    if [ -n "${v}" ]; then set_setting "cdn_origin_host" "${v}"; else unset_setting "cdn_origin_host"; fi
    ask_default "回源端口（内核监听）" "$(get_setting "cdn_origin_port" "${DEFAULT_CDN_ORIGIN_PORT}")" v
    [ -n "${v}" ] && set_setting "cdn_origin_port" "${v}"
    ask_default "CF 优选域名（对外连接，留空清除）" "$(get_setting "cdn_host" "")" v
    if [ -n "${v}" ]; then set_setting "cdn_host" "${v}"; else unset_setting "cdn_host"; fi
    ask_default "CDN 对外端口" "$(get_setting "cdn_port" "443")" v
    [ -n "${v}" ] && set_setting "cdn_port" "${v}"
    ;;
  7)
    ask_default "CDN 回源传输（ws / xhttp / both）" "$(manager_env_or_setting "cdn_transport" "ws")" v
    case "${v}" in
    ws | xhttp | both) set_setting "cdn_transport" "${v}" ;;
    *) print_err "只支持 ws / xhttp。" ;;
    esac
    ;;
  8)
    host="$(get_setting "cdn_origin_host" "")"
    [ -n "${host}" ] || host="$(manager_env_or_setting "cdn_host" "")"
    if [ -z "${host}" ]; then
      print_err "先设置回源域名（第 6 项）再处理证书。"
      return 1
    fi
    ask_default "证书方式（1 自签 / 2 上传文件路径）" "1" v
    if [ "${v}" = "2" ]; then
      local c k
      ask_default "证书文件路径（PEM）" "$(get_setting "cdn_cert" "")" c
      ask_default "私钥文件路径（PEM）" "$(get_setting "cdn_key" "")" k
      set_setting "cdn_cert" "${c}"
      set_setting "cdn_key" "${k}"
      cdn_cert_apply "${host}" || return 1
      print_ok "证书已导入。"
    else
      unset_setting "cdn_cert"
      unset_setting "cdn_key"
      cert_ensure "${host}" && cert_list
    fi
    ;;
  9)
    ask_default "SNI/域名" "$(manager_env_or_setting "sni" "${DEFAULT_TLS_SERVER}")" v
    cert_ensure "${v}" && cert_list
    ;;
  10)
    ask_default "IP 或域名（留空自动检测）" "$(get_setting "server_ip" "")" v
    if [ -n "${v}" ]; then set_setting "server_ip" "${v}"; else unset_setting "server_ip"; fi
    ;;
  0) return 0 ;;
  *) print_err "无效选择。" ;;
  esac
  print_dim "改完执行「生成配置并应用」重建节点（CDN / Argo 节点会自动同步）。"
  return 0
}

menu_global() {
  local choice v
  print_title "全局设置（对新节点生效）"
  printf '  %-2s %s（当前 %s）\n' "1" "通用 UUID" "$(get_setting "uuid" "自动生成")"
  printf '  %-2s %s\n' "2" "通用密码"
  printf '  %-2s %s\n' "3" "节点名称前缀"
  printf '  %-2s %s（当前 %s）\n' "4" "网络调优 BBR" "$(get_setting "net_tune" "1")"
  printf '  %-2s %s（当前 %s）\n' "5" "DNS 服务器" "$(get_setting "dns_servers" "系统解析")"
  printf '  %-2s %s（当前 %s）\n' "6" "直连域名 direct_host" "$(get_setting "direct_host" "服务器 IP")"
  printf '  %-2s %s（当前 %s）\n' "7" "调试日志" "$(get_setting "debug_flag" "0")"
  printf '  %-2s %s\n' "0" "返回"
  ask_default "选择" "0" choice
  case "${choice}" in
  1)
    ask_default "通用 UUID（留空清除）" "$(get_setting "uuid" "")" v
    if [ -n "${v}" ]; then set_setting "uuid" "${v}"; else unset_setting "uuid"; fi
    ;;
  2)
    ask_default "通用密码（留空清除）" "$(get_setting "password" "")" v
    if [ -n "${v}" ]; then set_setting "password" "${v}"; else unset_setting "password"; fi
    ;;
  3)
    ask_default "节点名称前缀（留空用主机名）" "$(get_setting "name" "")" v
    if [ -n "${v}" ]; then set_setting "name" "${v}"; else unset_setting "name"; fi
    ;;
  4)
    ask_default "BBR（1 开 / 0 关）" "$(get_setting "net_tune" "1")" v
    set_setting "net_tune" "${v}"
    [ "${v}" = "1" ] && tune_enable_bbr
    ;;
  5)
    ask_default "DNS（逗号分隔，留空用系统解析）" "$(get_setting "dns_servers" "")" v
    if [ -n "${v}" ]; then set_setting "dns_servers" "${v}"; else unset_setting "dns_servers"; fi
    ;;
  6)
    ask_default "直连域名（留空用服务器 IP）" "$(get_setting "direct_host" "")" v
    if [ -n "${v}" ]; then set_setting "direct_host" "${v}"; else unset_setting "direct_host"; fi
    ;;
  7)
    ask_default "调试日志（1 开 / 0 关）" "$(get_setting "debug_flag" "0")" v
    set_setting "debug_flag" "${v}"
    if [ "${v}" = "1" ]; then set_setting "log_level" "debug"; else set_setting "log_level" "warning"; fi
    ;;
  0) return 0 ;;
  *) print_err "无效选择。" ;;
  esac
  return 0
}

menu_substore() {
  local choice
  print_title "Sub-Store 上报"
  sub_status
  echo "  1) 配置后端 / 令牌 / 订阅名"
  echo "  2) 立即上报"
  echo "  3) 打印订阅地址"
  echo "  0) 返回"
  ask_default "选择" "0" choice
  case "${choice}" in
  1) sub_configure ;;
  2) sub_push ;;
  3) sub_link; echo ;;
  0) return 0 ;;
  *) print_err "无效选择。" ;;
  esac
  return 0
}

menu_service() {
  local choice
  print_title "服务 / 日志 / 状态"
  node_status
  echo "  1) 启动"
  echo "  2) 停止"
  echo "  3) 重启"
  echo "  4) 查看日志"
  echo "  5) 开机自启"
  echo "  6) 取消自启"
  echo "  7) 卸载"
  echo "  0) 返回"
  ask_default "选择" "0" choice
  case "${choice}" in
  1) service_start ;;
  2) service_stop ;;
  3) run_locked node_apply ;;
  4) service_logs 50 ;;
  5) service_enable && print_ok "已开启自启。" ;;
  6) service_disable && print_ok "已取消自启。" ;;
  7) install_uninstall ;;
  0) return 0 ;;
  *) print_err "无效选择。" ;;
  esac
  return 0
}
