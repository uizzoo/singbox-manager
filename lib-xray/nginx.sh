#!/usr/bin/env bash
# Legacy manager-owned nginx cleanup only; never manage system nginx.
nginx_stop() {
  local file="$BASE_DIR/nginx.pid" pid binary start attempt
  [ -f "$file" ] || return 0
  pid="$(read_pid_file "$file" 2>/dev/null || true)"
  [ -n "$pid" ] || { print_warn "旧 nginx PID 无效，保留文件供检查。"; return 0; }
  kill -0 "$pid" 2>/dev/null || { rm -f "$file"; return 0; }
  # Reuse the existing strict executable + exact master-title ownership proof.
  # Missing ownership helpers must fail closed, never fall back to kill -0.
  if ! declare -F uninstall_process_owned >/dev/null || ! declare -F uninstall_process_start >/dev/null; then
    print_warn "无法验证旧 nginx 归属，保留进程及 PID 文件。"
    return 0
  fi
  binary="$(command -v nginx 2>/dev/null || true)"
  start="$(uninstall_process_start "$pid" 2>/dev/null || true)"
  if [ -z "$binary" ] || [ -z "$start" ] || ! uninstall_process_owned "$pid" "$binary" nginx || [ "$(uninstall_process_start "$pid")" != "$start" ]; then
    print_warn "旧 nginx PID 未通过管理器归属校验，保留进程及 PID 文件。"
    return 0
  fi
  kill -QUIT "$pid" 2>/dev/null || return 1
  for attempt in 1 2 3 4 5; do
    if ! kill -0 "$pid" 2>/dev/null || [ "$(uninstall_process_start "$pid" 2>/dev/null || true)" != "$start" ]; then
      rm -f "$file"
      return 0
    fi
    sleep 1
  done
  print_err "旧管理器 nginx 尚未退出，保留 PID；请待连接结束后重新应用。"
  return 1
}
