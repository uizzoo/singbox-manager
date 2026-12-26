#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# 统一入口 mmb <command> [args...]

cli_main() {
  local cmd="${1:-}"
  [ "$#" -gt 0 ] && shift
  case "${cmd}" in
  "" | menu) menu_main ;;
  add) cli_add "$@" ;;
  list | ls) node_list ;;
  show) node_show "${1:-}" ;;
  edit) node_edit_field "${1:-}" ;;
  rotate) node_rotate "${1:-}" ;;
  rm | remove | del) node_remove_cmd "${1:-}" ;;
  apply) node_apply ;;
  sub)
    case "${1:-}" in
    --push | push) cli_sub_push ;;
    "" | status) sub_status ;;
    configure) sub_configure ;;
    *) cli_usage; return 1 ;;
    esac
    ;;
  link)
    case "${1:-}" in
    --proto | -p)
      shift
      link_show "${1:-}"
      ;;
    "") link_show ;;
    *) cli_usage; return 1 ;;
    esac
    ;;
  status) node_status ;;
  config | preview)
    if [ "${1:-}" = "--show" ] || [ "${1:-}" = "show" ]; then
      render_preview
    else
      node_apply
    fi
    ;;
  service)
    case "${1:-}" in
    start) service_start ;;
    stop) service_stop ;;
    restart) node_apply ;;
    logs) shift; service_logs "${1:-40}" ;;
    enable) service_enable ;;
    disable) service_disable ;;
    *) cli_usage; return 1 ;;
    esac
    ;;
  argo)
    case "${1:-}" in
    install) argo_install_binary ;;
    configure) argo_configure ;;
    start) argo_start ;;
    stop) argo_stop ;;
    status) argo_status ;;
    logs) shift; argo_logs "${1:-40}" ;;
    "" | *) argo_status ;;
    esac
    ;;
  cert)
    case "${1:-}" in
    generate | new)
      shift
      cert_ensure "${1:-${DEFAULT_TLS_SERVER}}" && cert_list
      ;;
    *) cert_list ;;
    esac
    ;;
  kernel)
    case "${1:-}" in
    install) install_kernel "${2:-0}" ;;
    *) "${MIHOMO_BIN}" -v ;;
    esac
    ;;
  uninstall) install_uninstall ;;
  help | -h | --help) cli_usage ;;
  *) print_err "未知命令：${cmd}"; cli_usage; return 1 ;;
  esac
}
