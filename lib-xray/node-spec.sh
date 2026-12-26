#!/usr/bin/env bash
set -eEuo pipefail
umask 077

# 环境变量驱动的自动安装规格层。
env_port() {
  local __env_key="$1"
  local __env_value
  __env_value="$(env_var "$__env_key")"
  if [ -z "$__env_value" ]; then
    return 1
  fi
  if ! [[ "$__env_value" =~ ^[0-9]+$ ]] || [ "$__env_value" -lt 1 ] || [ "$__env_value" -gt 65535 ]; then
    print_warn "环境变量 ${__env_key} 不是有效端口（1-65535）：${__env_value}，已忽略。"
    return 1
  fi
  printf '%s' "$__env_value"
}

auto_has_node_env() {
  local v
  for v in vlrt xrpt grpt wspt xwpt gwpt tupt hypt argo; do
    if [ -n "$(env_var "$v")" ]; then
      return 0
    fi
  done
  return 1
}

auto_collect_specs() {
  local entry var proto raw port
  for entry in \
    vlrt:vless-reality \
    xrpt:vless-xhttp-reality \
    grpt:vless-grpc-reality \
    wspt:vless-ws-cdn \
    xwpt:vless-xhttp-cdn \
    gwpt:vless-grpc-cdn \
    tupt:tuic-v5 \
    hypt:hy2; do
    var="${entry%%:*}"
    proto="${entry##*:}"
    raw="$(env_var "$var")"
    [ -n "${raw}" ] || continue
    if ! port="$(env_port "$var")"; then
      print_err "环境变量 ${var}=${raw} 不是有效端口。"
      return 1
    fi
    printf '%s %s\n' "${proto}" "${port}"
  done
  if auto_argo_requested; then
    raw="$(env_var "argo_pt")"
    if [ -z "${raw}" ]; then
      port=8001
    elif ! port="$(env_port "argo_pt")"; then
      print_err "环境变量 argo_pt=${raw} 不是有效端口。"
      return 1
    fi
    printf '%s %s\n' "vless-argo-multi" "${port}"
  fi
  return 0
}

auto_validate_spec_ports() {
  local specs="$1" line proto port t
  local -A used=()
  local -a transports=()
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    proto="${line%% *}"
    port="${line##* }"
    if [ "$proto" = "vless-argo-multi" ]; then
      IFS=',' read -r -a transports <<<"$(auto_argo_transports)"
      for t in "${transports[@]}"; do
        if [ "$port" -gt 65535 ]; then
          print_err "Argo 多传输回源端口超出 65535，请调小 argo_pt。"
          return 1
        fi
        if [ -n "${used[$port]:-}" ]; then
          print_err "端口冲突：${port} 同时用于 ${used[$port]} 和 Argo-${t}；请为每个协议设置不同端口。"
          return 1
        fi
        used[$port]="Argo-${t}"
        port=$((port + 1))
      done
      continue
    fi
    if [ -n "${used[$port]:-}" ]; then
      print_err "端口冲突：${port} 同时用于 ${used[$port]} 和 ${proto}；请为每个协议设置不同端口。"
      return 1
    fi
    used[$port]="$proto"
  done <<<"$specs"
}

auto_save_node() {
  local tag="$1"
  local node_json="$2"
  local secret_json="$3"
  save_node_bundle "$tag" "$node_json" "$secret_json"
}

auto_argo_requested() {
  local v
  v="$(env_var "argo")"
  case "${v,,}" in
  vlpt | vless | true | 1 | yes) return 0 ;;
  *) return 1 ;;
  esac
}

auto_argo_transport() {
  # 兼容保留：返回首个 transport
  auto_argo_transports | cut -d, -f1
}

# argo_transport 支持逗号多值（如 xhttp,ws）；去重、校验、保序，最多 3 个
auto_argo_transports() {
  local v raw out=''
  v="$(env_var "argo_transport")"
  [ -n "${v}" ] || v="xhttp"
  local IFS=','
  for t in ${v}; do
    t="${t,,}"; t="$(printf '%s' "${t}" | tr -d '[:space:]')"
    case "${t}" in
      ws|grpc|xhttp) ;;
      *) print_err "argo_transport 值非法：${t}（可选 ws/grpc/xhttp，逗号分隔多值）。"; return 1 ;;
    esac
    case ",${out}," in
      *,"${t}",*) ;;   # 去重
      *) out="${out:+${out},}${t}" ;;
    esac
  done
  [ -n "${out}" ] || out="xhttp"
  printf '%s' "${out}"
}

auto_positive_or_default() {
  local __env_key="$1"
  local __env_default="$2"
  local __env_value
  __env_value="$(env_var "$__env_key")"
  if [[ "$__env_value" =~ ^[0-9]+$ ]] && [ "$__env_value" -gt 0 ]; then
    printf '%s' "$__env_value"
  else
    printf '%s' "$__env_default"
  fi
}

auto_try_port() {
  local port="$1"
  local label="$2"
  if ! port_available "$port"; then
    print_warn "端口 ${port} 已被占用，跳过 ${label} 节点。"
    return 1
  fi
  return 0
}
