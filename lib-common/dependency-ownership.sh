#!/usr/bin/env bash
# Dependency receipts are data, never shell code. Shared between both managers.
# No test-root override: isolated tests rewrite literal paths before sourcing.
dependency_receipt_dir() { printf '%s' /usr/local/etc/singbox-manager-dependencies; }

dependency_safe_path() {
  local path="$1" part="" component mode
  [[ "$path" = /* && "$path" != / ]] || return 1
  local -a components=()
  IFS=/ read -r -a components <<<"$path"
  for component in "${components[@]}"; do
    [[ -n "$component" ]] || continue
    [[ "$component" != . && "$component" != .. ]] || return 1
    part="$part/$component"
    [[ ! -L "$part" ]] || return 1
    if [[ -e "$part" ]]; then
      [[ "$(stat -c %u "$part")" = 0 ]] || return 1
      # A writable ancestor allows a different user to replace the receipt.
      mode="$(stat -c %a "$part")" || return 1
      [[ "$mode" =~ ^[0-7]{3,4}$ ]] && (( (8#$mode & 8#022) == 0 )) || return 1
    fi
  done
}


# Both managers serialize dependency installs/upgrades/removals. mkdir is portable
# on Alpine too. A crash leaves a stale lock: fail closed, never delete it blindly.
dependency_transaction() (
  local dir lock
  dir="$(dependency_receipt_dir)"; lock="$dir/.transaction"
  dependency_safe_path "$lock" && mkdir -p "$dir" && chmod 700 "$dir" || {
    print_warn "依赖归属目录不可信，跳过依赖操作。"; return 1; }
  mkdir "$lock" 2>/dev/null || {
    print_warn "依赖操作锁已存在（并发操作或上次异常中断）：$lock；保留依赖，请确认无安装/卸载在运行后人工清理锁。"; return 1; }
  trap 'rmdir -- "$lock" 2>/dev/null || true' EXIT
  "$@"
)

dependency_hash() { sha256sum "$1" | awk '{print $1}'; }

dependency_receipt_read() {
  local dep="$1" file
  file="$(dependency_receipt_dir)/$dep"
  dependency_safe_path "$file" && [[ -f "$file" ]] || return 1
  mapfile -t dependency_receipt <"$file"
  [[ "${#dependency_receipt[@]}" = 7 && "${dependency_receipt[0]}" = SBM-dependency-v1 ]] || return 1
  [[ "${dependency_receipt[1]}" = singbox-manager || "${dependency_receipt[1]}" = xray-manager ]] || return 1
  [[ "${dependency_receipt[3]}" =~ ^[a-f0-9]{64}$ ]] || return 1
}

dependency_receipt_write() {
  local dep="$1" binary="$2" pm="$3" packages="$4" baseline="$5" dir file digest
  dir="$(dependency_receipt_dir)"; file="$dir/$dep"
  dependency_safe_path "$file" && dependency_safe_path "$binary" && [[ -f "$binary" ]] || return 1
  digest="$(dependency_hash "$binary")" || return 1
  [[ "$digest" =~ ^[a-f0-9]{64}$ ]] || return 1
  [[ "${SERVICE_NAME:-}" = singbox-manager || "${SERVICE_NAME:-}" = xray-manager ]] || return 1
  mkdir -p "$dir" && chmod 700 "$dir" || return 1
  local tmp
  tmp="$(mktemp "$dir/.receipt.XXXXXX")" || return 1
  if ! printf '%s\n' SBM-dependency-v1 "$SERVICE_NAME" "$binary" "$digest" "$pm" "$packages" "$baseline" >"$tmp"; then
    rm -f -- "$tmp"; return 1
  fi
  if ! { chmod 600 "$tmp" && mv -f -- "$tmp" "$file"; }; then
    rm -f -- "$tmp"; return 1
  fi
}

# Called BEFORE replacing cloudflared. Never adopt an existing third-party file.
dependency_cloud_claimable() {
  [[ "$CLOUDFLARED_BIN" = /usr/local/bin/cloudflared ]] || return 1
  dependency_safe_path "$CLOUDFLARED_BIN" || return 1
  if [[ ! -e "$CLOUDFLARED_BIN" ]]; then return 0; fi
  local -a dependency_receipt=()
  dependency_receipt_read cloudflared &&
    [[ "${dependency_receipt[2]}" = "$CLOUDFLARED_BIN" && "${dependency_receipt[3]}" = "$(dependency_hash "$CLOUDFLARED_BIN")" ]]
}

dependency_pm() {
  if command -v apk >/dev/null 2>&1; then printf apk
  elif command -v apt-get >/dev/null 2>&1; then printf apt
  elif command -v dnf >/dev/null 2>&1; then printf dnf
  elif command -v yum >/dev/null 2>&1; then printf yum
  else return 1; fi
}

# Only nginx family packages, never generic dependencies (openssl, libc, etc.).
dependency_nginx_packages() (
  set -o pipefail
  local pm="$1" all
  case "$pm" in
    apt) all="$(dpkg-query -W -f='${binary:Package} ${db:Status-Status}\n')" || return 1
      printf '%s\n' "$all" | awk '$2 == "installed" {sub(/:.*/, "", $1); print $1}' ;;
    apk) apk info || return 1 ;;
    dnf|yum) rpm -qa --qf '%{NAME}\n' || return 1 ;;
    *) return 1 ;;
  esac | awk '/^(nginx[a-z0-9+.-]*|libnginx-mod-[a-z0-9+.-]+)$/ {print}' | LC_ALL=C sort -u
)

# Hash all configuration and conventional web roots, including symlink targets.
# Directory symlinks / special files cannot safely be inventoried: fail closed.
dependency_nginx_snapshot() {
  local root file paths target
  local -a roots=(/etc/nginx /usr/share/nginx /var/www /lib/systemd/system/nginx.service /usr/lib/systemd/system/nginx.service /etc/init.d/nginx /etc/conf.d/nginx)
  for root in "${roots[@]}"; do
    [[ -e "$root" || -L "$root" ]] || continue
    if [[ -f "$root" && ! -L "$root" ]]; then sha256sum "$root" || return 1; continue; fi
    [[ -d "$root" && ! -L "$root" ]] || return 1
    paths="$(find "$root" -print)" || return 1
    while IFS= read -r file; do
      [[ "$file" != *$'	'* ]] || return 1
      if [[ -L "$file" ]]; then
        [[ -f "$file" ]] || return 1
        target="$(readlink "$file")" || return 1
        printf 'link %s %s\n' "$file" "$target"
        sha256sum "$file" || return 1
      elif [[ -f "$file" ]]; then sha256sum "$file" || return 1
      elif [[ -d "$file" ]]; then printf 'dir %s\n' "$file"
      else return 1; fi
    done <<<"$paths"
  done
}

dependency_nginx_baseline() {
  local snapshot
  snapshot="$(dependency_nginx_snapshot)" || return 1
  printf '%s' "$snapshot" | LC_ALL=C sort | sha256sum | awk '{print $1}'
}

dependency_nginx_empty() {
  local root entries
  for root in /lib/systemd/system/nginx.service /usr/lib/systemd/system/nginx.service /etc/init.d/nginx /etc/conf.d/nginx; do
    [[ ! -e "$root" && ! -L "$root" ]] || return 1
  done
  for root in /etc/nginx /usr/share/nginx /var/www; do
    [[ -e "$root" || -L "$root" ]] || continue
    [[ -d "$root" && ! -L "$root" ]] || return 1
    entries="$(find "$root" -mindepth 1 -print)" || return 1
    [[ -z "$entries" ]] || return 1
  done
}

dependency_retain() { print_warn "保留 $1：$2"; }

# This is not a proof of arbitrary future use. Unknown registrations/configs are
# deliberately retained; receipts plus conservative checks cover managed installs.
dependency_unused() {
  local dep="$1" binary="$2" path proc exe arg matches rc
  for path in /usr/local/etc/singbox-manager /usr/local/etc/xray-manager /usr/local/lib/singbox-manager /usr/local/lib/xray-manager; do
    [[ "$path" = "$BASE_DIR" || "$path" = "$LIB_DIR" ]] && continue
    if [[ -e "$path" || -L "$path" ]]; then dependency_reason="检测到另一管理器 $path，可能共用"; return 1; fi
  done
  for proc in /proc/[0-9]*; do
    [[ -d "$proc" ]] || continue
    [[ "${proc##*/}" != "$$" && "${proc##*/}" != "$BASHPID" ]] || continue
    [[ -r "$proc/cmdline" ]] || { dependency_reason="无法检查进程 $proc"; return 1; }
    exe="$(readlink "$proc/exe" 2>/dev/null || true)"
    case "$exe" in "$binary"|"$binary (deleted)"|*/"$dep"|*/"$dep (deleted)") dependency_reason="仍有 $dep 进程 $proc"; return 1 ;; esac
    while IFS= read -r -d '' arg; do
      case "$arg" in *"$dep"*) dependency_reason="进程 $proc 引用 $dep"; return 1 ;; esac
    done <"$proc/cmdline"
  done
  if [[ "$dep" = cloudflared ]]; then
    for path in /etc/cloudflared /usr/local/etc/cloudflared /root/.cloudflared /home/*/.cloudflared; do
      if [[ -e "$path" || -L "$path" ]]; then dependency_reason="发现外部隧道配置 $path"; return 1; fi
    done
  fi
  for path in /etc/systemd/system /lib/systemd/system /usr/lib/systemd/system /etc/init.d /etc/cron.d /etc/cron.hourly /etc/cron.daily /etc/cron.weekly /etc/cron.monthly /etc/crontab /var/spool/cron /etc/systemd/user /usr/lib/systemd/user /etc/supervisor /etc/supervisord.conf; do
    [[ -e "$path" ]] || continue
    rc=0; matches="$(grep -RlE -- "$dep" "$path" 2>/dev/null)" || rc=$?
    [[ "$rc" -le 1 ]] || { dependency_reason="无法完整检查服务/计划任务 $path"; return 1; }
    while IFS= read -r path; do
      [[ -n "$path" ]] || continue
      case "$path" in
        "$SYSTEMD_SERVICE_FILE"|"$SYSTEMD_WATCHDOG_SERVICE_FILE"|"$SYSTEMD_WATCHDOG_TIMER_FILE"|"$OPENRC_SERVICE_FILE") continue ;;
      esac
      # Vendor nginx launchers are owned by its package; local overrides are not.
      if [[ "$dep" = nginx ]]; then
        case "$path" in /lib/systemd/system/nginx.service|/usr/lib/systemd/system/nginx.service|/etc/init.d/nginx) continue ;; esac
        case "$path" in /etc/systemd/system/*.wants/nginx.service)
          [[ -L "$path" ]] && continue ;;
        esac
      fi
      dependency_reason="外部服务/计划任务引用：$path"; return 1
    done <<<"$matches"
  done
}

# No inherited YES/noninteractive flag can authorize adopting a legacy install.
dependency_legacy_confirm() {
  local dep="$1" answer
  [[ -t 0 && -t 1 ]] || return 1
  printf '旧版 %s 无归属记录。确认仅由本管理器安装、无其他站点/隧道/脚本依赖？输入 REMOVE-%s 才删除：[默认保留] ' "$dep" "$dep"
  IFS= read -r answer || return 1
  [[ "$answer" = "REMOVE-$dep" ]]
}

# Simulate apt/apk and reject any deletion outside the exact recorded package set.
# RPM's dependency transaction test rejects removal needed by another package;
# disable yum/dnf clean-requirements explicitly (never autoremove).
dependency_nginx_remove_packages() {
  local pm="$1" packages="$2" plan removed item
  local -a names=()
  read -r -a names <<<"$packages"
  [[ "${#names[@]}" -gt 0 ]] || return 1
  for item in "${names[@]}"; do [[ "$item" =~ ^(nginx[a-z0-9+.-]*|libnginx-mod-[a-z0-9+.-]+)$ && "$item" != *'/'* ]] || return 1; done
  case "$pm" in
    apt)
      plan="$(LC_ALL=C apt-get -s -o APT::Get::AutomaticRemove=false remove -- "${names[@]}" 2>&1)" || return 1
      if printf '%s\n' "$plan" | grep -q '^Inst '; then return 1; fi
      removed="$(printf '%s\n' "$plan" | awk '$1 == "Remv" {sub(/:.*/, "", $2); print $2}')"
      ;;
    apk)
      plan="$(LC_ALL=C apk del --simulate "${names[@]}" 2>&1)" || return 1
      if printf '%s\n' "$plan" | grep -Eq ' (Installing|Upgrading|Downgrading|Reinstalling) '; then return 1; fi
      removed="$(printf '%s\n' "$plan" | awk '$2 == "Purging" {print $3}')"
      ;;
    dnf|yum)
      rpm -e --test "${names[@]}" >/dev/null 2>&1 || return 1
      "$pm" -y --setopt=clean_requirements_on_remove=False remove "${names[@]}" || return 1
      return 0 ;;
    *) return 1 ;;
  esac
  [[ -n "$removed" ]] || return 1
  while IFS= read -r item; do
    [[ " $packages " = *" $item "* ]] || return 1
  done <<<"$removed"
  for item in "${names[@]}"; do
    printf '%s\n' "$removed" | grep -Fxq "$item" || return 1
  done
  case "$pm" in
    apt) DEBIAN_FRONTEND=noninteractive apt-get -y -o APT::Get::AutomaticRemove=false remove -- "${names[@]}" ;;
    apk) apk del "${names[@]}" ;;
  esac
}

dependency_uninstall_one() {
  local dep="$1" binary="" pm="" packages="" baseline="" receipt_file
  local dependency_reason="" owned=false
  local -a dependency_receipt=()
  receipt_file="$(dependency_receipt_dir)/$dep"
  if [[ "$dep" = cloudflared ]]; then binary="$CLOUDFLARED_BIN"
  else binary="$(command -v nginx || true)"; fi
  if [[ -z "$binary" || ! -e "$binary" ]]; then return 0; fi
  dependency_safe_path "$binary" || { dependency_retain "$dep" "二进制路径/权限/符号链接无法确认"; return 0; }
  dependency_unused "$dep" "$binary" || { dependency_retain "$dep" "$dependency_reason"; return 0; }
  if dependency_receipt_read "$dep"; then
    [[ "${dependency_receipt[2]}" = "$binary" && "${dependency_receipt[3]}" = "$(dependency_hash "$binary")" ]] || {
      dependency_retain "$dep" "二进制与安装凭据不符（可能被其他软件更新）"; return 0; }
    owned=true
  elif [[ -e "$receipt_file" || -L "$receipt_file" ]]; then
    dependency_retain "$dep" "归属凭据损坏或权限不安全"; return 0
  fi
  if [[ "$dep" = nginx ]]; then
    pm="$(dependency_pm)" || { dependency_retain nginx "无法识别安装包管理器"; return 0; }
    packages="$(dependency_nginx_packages "$pm")" || { dependency_retain nginx "无法查询安装包"; return 0; }
    packages="$(printf '%s\n' "$packages" | paste -sd ' ' -)"
    [[ -n "$packages" ]] || { dependency_retain nginx "非受支持的 nginx 包安装，不能直接删除二进制"; return 0; }
    if [[ "$owned" = true ]]; then
      baseline="$(dependency_nginx_baseline)" || { dependency_retain nginx "无法完整检查站点配置"; return 0; }
      [[ "${dependency_receipt[4]}" = "$pm" && "${dependency_receipt[5]}" = "$packages" && "${dependency_receipt[6]}" = "$baseline" ]] || {
        dependency_retain nginx "安装包集合或站点配置/网页已变化，可能有第三方站点"; return 0; }
    elif ! dependency_nginx_empty; then
      dependency_retain nginx "旧版无站点基线且存在系统站点配置/网页，不能盲目删除已有网站；请先人工审查迁移"; return 0
    fi
  fi
  if [[ "$owned" != true ]] && ! dependency_legacy_confirm "$dep"; then
    dependency_retain "$dep" "旧版无归属凭据，未取得独立交互确认（非交互默认保留）"; return 0
  fi
  if [[ "$dep" = nginx ]]; then
    if ! dependency_nginx_remove_packages "$pm" "$packages"; then
      dependency_retain nginx "包卸载模拟/依赖检查或事务失败；可能影响第三方软件，未宣称删除"; return 0
    fi
    if [[ -e "$binary" ]]; then dependency_retain nginx "包事务后仍存在可执行文件，需人工检查"; return 0; fi
    print_ok "nginx 已通过 $pm 卸载；系统站点配置/网页不做递归删除。"
  else
    [[ "$binary" = /usr/local/bin/cloudflared ]] && uninstall_no_mounts "$binary" || { dependency_retain cloudflared "非默认路径或存在挂载"; return 0; }
    # Refuse even a manually claimed binary if any package owns its pathname.
    if { command -v dpkg-query >/dev/null 2>&1 && dpkg-query -S "$binary" >/dev/null 2>&1; } ||
       { command -v rpm >/dev/null 2>&1 && rpm -qf "$binary" >/dev/null 2>&1; } ||
       { command -v apk >/dev/null 2>&1 && apk info --who-owns "$binary" >/dev/null 2>&1; }; then
      dependency_retain cloudflared "该文件属于系统包，不能按下载文件删除"; return 0
    fi
    rm -f -- "$binary" || { dependency_retain cloudflared "删除失败"; return 0; }
    print_ok "cloudflared 本机二进制已删除（未操作远端隧道/DNS）。"
  fi
  if [[ "$owned" = true ]]; then rm -f -- "$receipt_file" || print_warn "依赖已删除，但归属凭据清理失败。"; fi
}

dependency_uninstall() {
  dependency_transaction dependency_uninstall_locked || print_warn "依赖操作未完成，未确认删除的依赖均保留。"
}

dependency_uninstall_locked() {
  dependency_uninstall_one cloudflared
  dependency_uninstall_one nginx
}
