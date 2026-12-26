#!/usr/bin/env bash
# lib-common/sub-report.sh — Sub-Store 上报（双内核共用）。
# reference/substore-subs.js:262-294 GET 默认 success(res, sub)，raw 才返回裸对象；
# :296-349 PATCH 返回 success(res, newSub)，:395-418 创建撞键为 DUPLICATE_KEY。
substore_base() {
  local base
  base="$(manager_env_or_setting sub_domain '')"
  # mihomo 套件沿用 sub_backend 键；sing-box/xray 用 sub_domain。
  [ -n "$base" ] || base="$(manager_env_or_setting sub_backend '')"
  [ -n "$base" ] || return 1
  case "$base" in http://* | https://*) ;; *) base="https://$base" ;; esac
  printf '%s' "${base%/}"
}
substore_token() { manager_env_or_setting sub_token ''; }
substore_target() {
  local t
  t="$(manager_env_or_setting sub_target SingBox)"
  case "${t,,}" in
    singbox|sing-box) printf 'SingBox' ;;
    clashmeta|clash|mihomo|clash-meta) printf 'ClashMeta' ;;
    json) printf 'JSON' ;;
    *) printf '%s' "$t" ;;
  esac
}
substore_collection() { manager_env_or_setting sub_collection ''; }
substore_links_file() { printf '%s/links.txt' "$(sub_dir)"; }
# 独立上报锁：与 manager 主锁（.lock）分开，避免 watchdog/手动上报并发时
# 两个流程各自拿到主锁的不同阶段、同时 GET→PATCH 造成后写覆盖先写。
# 用 flock 文件锁；无 flock 时 mkdir 锁目录兜底（陈旧锁自愈）。
sub_report_lock_file() { printf '%s/.sub-report.lock' "$(sub_dir)"; }
sub_report_lock_dir() { printf '%s.d' "$(sub_report_lock_file)"; }
sub_report_lock_acquire() {
  local start now
  if [ "${SUB_REPORT_LOCK_HELD:-}" = 1 ]; then return 0; fi
  start="$(date +%s)"
  mkdir -p "$(sub_dir)" 2>/dev/null || true
  if command_exists flock; then
    exec {SUB_REPORT_LOCK_FD}>"$(sub_report_lock_file)" || return 1
    while ! flock -n "${SUB_REPORT_LOCK_FD}" 2>/dev/null; do
      now="$(date +%s)"
      if [ $((now - start)) -ge "${SUB_REPORT_LOCK_TIMEOUT:-60}" ]; then
        eval "exec ${SUB_REPORT_LOCK_FD}>&-" 2>/dev/null || true
        SUB_REPORT_LOCK_FD=""
        print_err '等待订阅上报锁超时（另一上报正在进行）。'
        return 1
      fi
      sleep 1
    done
  else
    while ! mkdir "$(sub_report_lock_dir)" 2>/dev/null; do
      now="$(date +%s)"
      if [ $((now - start)) -ge "${SUB_REPORT_LOCK_TIMEOUT:-60}" ]; then
        print_err '等待订阅上报锁超时（另一上报正在进行）。'
        return 1
      fi
      local age
      age="$(stat -c %Y "$(sub_report_lock_dir)" 2>/dev/null || printf 0)"
      now="$(date +%s)"
      if [ "$((now - age))" -gt "$(( ${SUB_REPORT_LOCK_TIMEOUT:-60} * 4 ))" ]; then
        print_warn '检测到陈旧上报锁目录，强制清除。'
        rm -rf -- "$(sub_report_lock_dir)"
        continue
      fi
      sleep 1
    done
  fi
  SUB_REPORT_LOCK_HELD=1
}
sub_report_lock_release() {
  [ "${SUB_REPORT_LOCK_HELD:-}" = 1 ] || return 0
  if command_exists flock && [ -n "${SUB_REPORT_LOCK_FD:-}" ]; then
    flock -u "${SUB_REPORT_LOCK_FD}" 2>/dev/null || true
    eval "exec ${SUB_REPORT_LOCK_FD}>&-" 2>/dev/null || true
    SUB_REPORT_LOCK_FD=""
  else
    rmdir "$(sub_report_lock_dir)" 2>/dev/null || true
  fi
  SUB_REPORT_LOCK_HELD=0
}
substore_last_uploaded_file() { printf '%s/last-uploaded.txt' "$(sub_dir)"; }
substore_shared_name() {
  local name
  name="$(manager_env_or_setting sub_shared_name '')"
  [ -n "$name" ] || name="$(sub_machine)"
  printf '%s' "$name"
}

# 严格区分 wrapped/raw、空字符串、缺字段、错误响应；只修改 local 订阅。
sub_remote_content() {
  jq -ers --arg name "${2:-}" '
    if length != 1 then error("multiple JSON values") else .[0] end
    | if type != "object" then error("not an object")
      elif has("status") then
        if .status == "success" and (has("error") | not) and (.data | type) == "object"
        then .data else error("unsuccessful envelope") end
      elif has("data") or has("error") then error("ambiguous object") else . end
    | if .source == "local" and (.name | type) == "string"
        and ($name == "" or .name == $name) and (.content | type) == "string"
      then .content else error("invalid local subscription") end
    | gsub("\r\n"; "\n")
    | if test("[\u0000\r]") then error("invalid control character") else . end
  ' "$1" 2>/dev/null
}
sub_response_error() {
  jq -es --arg code "$2" '
    length == 1 and (.[0] | type == "object" and
      (.status == "error" or .status == "failed") and .error.code == $code)
  ' "$1" >/dev/null 2>&1
}
# 判断 GET /api/subs 列表响应里是否存在指定订阅名。
# 返回 0=存在，1=明确不存在，2=无法判断（格式/响应不可解析）。
# Sub-Store 的 getSubscription 在订阅缺失时会因自身 bug 抛 500，
# 因此只在列表能明确判定时才决定新建，避免误覆盖他机订阅。
sub_subscription_exists() {
  local verdict
  verdict="$(jq -rs --arg name "$2" '
    def extract:
      if length != 1 then error("multiple JSON values") else .[0] end
      | if type == "object" and has("status") then
          if .status == "success" and ((.data | type) == "array" or (.data | type) == "object") then .data
          else error("unsuccessful envelope") end
        elif type == "array" or type == "object" then .
        else error("invalid list") end;
    extract
    | if type == "array" then
        (any(.[]; (.name | type) == "string" and .name == $name) | if . then "yes" else "no" end)
      elif type == "object" then (if has($name) then "yes" else "no" end)
      else error("invalid subs collection") end
  ' "$1" 2>/dev/null)" || return 2
  [ "$verdict" = yes ] && return 0
  [ "$verdict" = no ] && return 1
  return 2
}
# 从 GET /api/subs 列表响应中提取指定名称的订阅对象，供 sub_remote_content 严格校验。
sub_sub_from_list() {
  jq -ers --arg name "$2" '
    def unwrap:
      if length != 1 then error("multiple JSON values") else .[0] end
      | if type == "object" and has("status") then
          if .status == "success" and ((.data | type) == "array" or (.data | type) == "object") then .data
          else error("unsuccessful envelope") end
        elif type == "array" or type == "object" then .
        else error("invalid list") end;
    unwrap
    | if type == "array" then map(select((.name | type) == "string" and .name == $name))
      elif type == "object" then (if has($name) then [.[$name]] else [] end)
      else error("invalid subs collection") end
    | if length == 1 then .[0] else error("subscription not unique or missing") end
  ' "$1" >"$3" 2>/dev/null
}
# 校验失败时打印可读差异摘要（仅节点名，不泄露 token）。
print_verify_diff() {
  local response_file="$1" expected_file="$2" name="$3"
  local decoded
  decoded="$(mktemp)" || return 0
  if sub_remote_content "$response_file" "$name" >"$decoded" 2>/dev/null; then
    print_warn '校验失败：远端内容与期望不一致，以下为差异摘要（< 远端 / > 本机期望）：'
    diff -u --label remote --label expected "$decoded" "$expected_file" 2>/dev/null | head -n 40 >&2 || true
  else
    print_warn '校验失败：远端响应无法通过订阅内容解析（可能 CDN 缓存了错误响应或订阅名不匹配）。'
    head -c 300 "$response_file" >&2 2>/dev/null || true
    printf '\n' >&2
  fi
  rm -f "$decoded"
  return 0
}
# 验证完整合并结果（含他机行、空行分组及顺序），不是只检查本机存在。
sub_verify_remote() {
  local decoded result=1
  decoded="$(mktemp)" || return 1
  if sub_remote_content "$1" "${3:-}" >"$decoded"; then
    if jq -en --rawfile actual "$decoded" --rawfile expected "$2" '
      def trim_front:
        if length > 0 and .[0] == "" then .[1:] | trim_front else . end;
      def trim_back:
        if length > 0 and .[-1] == "" then .[0:(length-1)] | trim_back else . end;
      def lines:
        gsub("\r\n"; "\n") | split("\n") | trim_front | trim_back;
      ($actual | lines) == ($expected | lines)
    ' >/dev/null 2>&1; then result=0; fi
  fi
  rm -f "$decoded"
  [ "$result" = 0 ] || print_verify_diff "$1" "$2" "${3:-}"
  return "$result"
}

# 百分号按字节还原 UTF-8，不把 + 当空格、不执行输入。
# 无效编码/控制字符不产生身份，宁可保留旧节点也不能模糊删除第三方。
sub_decode_node_name() {
  local input="$1" output='' char hex
  while [ -n "$input" ]; do
    char="${input:0:1}"; input="${input:1}"
    if [ "$char" = '%' ]; then
      hex="${input:0:2}"
      [[ "$hex" =~ ^[[:xdigit:]]{2}$ ]] || return 1
      [ "$hex" != 00 ] || return 1
      printf -v char '%b' "\x$hex"
      input="${input:2}"
    fi
    [[ "$char" != [[:cntrl:]] ]] || return 1
    output+="$char"
  done
  [ -n "$output" ] || return 1
  printf '%s' "$output"
}
sub_trim_value() {
  local value="$1"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  printf '%s' "$value"
}
# 节点身份 = host:port：literal IP 或域名，统一小写；域名同样参与 VPS 识别。
sub_validate_endpoint() {
  local host="$1" port="$2" compressed groups part octet label=""
  local -a octets ipv6_groups labels
  [[ "$port" =~ ^[0-9]+$ ]] || return 1
  [ "${#port}" -le 5 ] || return 1
  [ "$((10#$port))" -ge 1 ] && [ "$((10#$port))" -le 65535 ] || return 1
  if [[ "$host" =~ ^\[(.+)\]$ ]]; then host="${BASH_REMATCH[1]}"; fi
  [ -n "$host" ] || return 1
  [[ "$host" != *[[:space:]]* && "$host" != *[[:cntrl:]]* ]] || return 1
  if [[ "$host" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    IFS=. read -r -a octets <<<"$host"
    [ "${#octets[@]}" = 4 ] || return 1
    for octet in "${octets[@]}"; do
      [ "${#octet}" -le 3 ] && [ "$((10#$octet))" -le 255 ] || return 1
    done
    printf '%s:%s' "$host" "$((10#$port))"
    return 0
  fi
  host="${host,,}"
  if [[ "$host" == *:* ]]; then
    [[ "$host" != *:::* ]] || return 1
    compressed=0
    if [[ "$host" == *::* ]]; then
      compressed=1; part="${host#*::}"
      [[ "$part" != *::* ]] || return 1
    else
      [[ "$host" != :* && "$host" != *: ]] || return 1
    fi
    IFS=: read -r -a ipv6_groups <<<"$host"
    groups=0
    for part in "${ipv6_groups[@]}"; do
      [ -n "$part" ] || continue
      [ "${#part}" -le 4 ] && [[ "$part" =~ ^[0-9a-f]+$ ]] || return 1
      groups=$((groups + 1))
    done
    if [ "$compressed" = 1 ]; then [ "$groups" -lt 8 ] || return 1
    else [ "$groups" = 8 ] || return 1; fi
    printf '%s:%s' "$host" "$((10#$port))"
    return 0
  fi
  if [[ "$host" == *. ]]; then host="${host%.}"; fi
  [ -n "$host" ] || return 1
  [ "${#host}" -le 253 ] || return 1
  [[ "$host" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*$ ]] || return 1
  IFS=. read -r -a labels <<<"$host"
  for label in "${labels[@]}"; do
    [ "${#label}" -le 63 ] || return 1
  done
  printf '%s:%s' "$host" "$((10#$port))"
}
sub_node_identity() {
  local line="$1" rest authority host port query part name proto endpoint
  local -a query_parts parts
  SUB_NODE_NAME=''; SUB_NODE_ENDPOINT=''
  # Surge/Loon 专有格式：名字 = snell, host, port, psk=..., version=...
  if [[ ! "$line" =~ ^[a-zA-Z][a-zA-Z0-9+.-]*:// ]]; then
    [[ "$line" == *"="* ]] || return 0
    name="$(sub_trim_value "${line%%=*}")"
    [ -n "$name" ] || return 0
    [[ "$name" != *[[:cntrl:]]* ]] || return 0
    rest="${line#*=}"
    IFS=',' read -r -a parts <<<"$rest"
    [ "${#parts[@]}" -ge 3 ] || return 0
    proto="$(sub_trim_value "${parts[0]}")"
    case "${proto,,}" in snell|opensnell) ;; *) return 0 ;; esac
    SUB_NODE_NAME="$name"
    host="$(sub_trim_value "${parts[1]}")"
    port="$(sub_trim_value "${parts[2]}")"
    endpoint="$(sub_validate_endpoint "$host" "$port" 2>/dev/null)" || endpoint=''
    [ -z "$endpoint" ] || SUB_NODE_ENDPOINT="$endpoint"
    return 0
  fi
  [[ "$line" =~ ^(vless|trojan|hysteria2|hy2|snell|tuic|anytls|ss|socks5?):// ]] || return 0
  if [[ "$line" == *'#'* ]]; then
    SUB_NODE_NAME="$(sub_decode_node_name "${line#*#}" 2>/dev/null)" || SUB_NODE_NAME=''
  fi
  rest="${line#*://}"; rest="${rest%%#*}"
  query=''
  [[ "$rest" != *'?'* ]] || query="${rest#*\?}"
  authority="${rest%%\?*}"; authority="${authority%%/*}"; authority="${authority##*@}"
  if [[ "$authority" =~ ^\[([^]]+)\]:([0-9]+)$ ]]; then
    host="${BASH_REMATCH[1]}"; port="${BASH_REMATCH[2]}"
  elif [[ "$authority" =~ ^([^:]+):([0-9]+)$ ]]; then
    host="${BASH_REMATCH[1]}"; port="${BASH_REMATCH[2]}"
  else return 0; fi
  # literal IP 仍保守处理：编码参数、重复 type 或 transport 等含糊情况只按名字匹配。
  # 域名节点无论 ws/xhttp/回源参数，均按域名+端口识别。
  if [[ "$host" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ || "$host" == *:* ]]; then
    [[ "$query" != *'%'* ]] || return 0
    IFS='&' read -r -a query_parts <<<"$query"
    for part in "${query_parts[@]}"; do
      case "$part" in
        type=tcp|'') ;;
        type=* | host=* | plugin=* | transport=* | network=*) return 0 ;;
      esac
    done
  fi
  endpoint="$(sub_validate_endpoint "$host" "$port" 2>/dev/null)" || endpoint=''
  [ -z "$endpoint" ] || SUB_NODE_ENDPOINT="$endpoint"
}
# 调用方 sub_merge_lines 中通过动态作用域提供 previous/new_lines/endpoints/names/name_endpoints。
sub_line_is_local() {
  local line="$1" SUB_NODE_NAME SUB_NODE_ENDPOINT local_endpoint
  [ -n "${previous[$line]:-}" ] && return 0
  [ -n "${new_lines[$line]:-}" ] && return 0
  sub_node_identity "$line"
  if [ -n "$SUB_NODE_ENDPOINT" ] && [ -n "${endpoints[$SUB_NODE_ENDPOINT]:-}" ]; then return 0; fi
  if [ -n "$SUB_NODE_NAME" ] && [ -n "${names[$SUB_NODE_NAME]:-}" ]; then
    local_endpoint="${name_endpoints[$SUB_NODE_NAME]:-}"
    if [ -z "$local_endpoint" ] || [ -z "$SUB_NODE_ENDPOINT" ] || [ "$local_endpoint" = "$SUB_NODE_ENDPOINT" ]; then
      return 0
    fi
  fi
  return 1
}
sub_node_group_key() {
  local line="$1" rest authority host SUB_NODE_NAME SUB_NODE_ENDPOINT
  sub_node_identity "$line"
  if [ -n "$SUB_NODE_ENDPOINT" ]; then printf 'endpoint:%s' "$SUB_NODE_ENDPOINT"; return 0; fi
  if [[ "$line" =~ ^[a-zA-Z][a-zA-Z0-9+.-]*:// ]]; then
    rest="${line#*://}"; rest="${rest%%#*}"; rest="${rest%%\?*}"
    authority="${rest%%/*}"; authority="${authority##*@}"
    if [[ "$authority" =~ ^\[([^]]+)\] ]]; then
      host="${BASH_REMATCH[1],,}"; printf 'host:%s' "$host"; return 0
    fi
    if [[ "$authority" =~ ^([^:]+) ]]; then
      host="${BASH_REMATCH[1],,}"; printf 'host:%s' "$host"; return 0
    fi
  fi
  printf 'line:%s' "$line"
}
sub_merge_lines() {
  # $1 remote, $2 local snapshot, $3 previous successful local snapshot.
  # 空行分隔每个 VPS 块；同一块（或旧无空行内容中按 IP/host/endpoint 分组）覆盖，其他块保留。
  local line block current_block="" cur_key="" prev_key="" cur_block="" local_block first=1
  local -a local_lines=() remote_blocks=() kept_blocks=()
  local -A previous=() names=() endpoints=() new_lines=() name_endpoints=() seen_local=() seen_remote=()
  local has_blocks=0
  [ -r "$1" ] && [ -r "$2" ] || return 1
  if [ -e "$3" ]; then
    [ -r "$3" ] || return 1
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line%$'\r'}"; [ -n "$line" ] || continue
      previous["$line"]=1
    done <"$3"
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"; [ -n "$line" ] || continue
    [ -z "${seen_local[$line]:-}" ] || continue
    seen_local["$line"]=1
    local_lines+=("$line")
    new_lines["$line"]=1
    sub_node_identity "$line"
    [ -z "$SUB_NODE_NAME" ] || names["$SUB_NODE_NAME"]=1
    if [ -n "$SUB_NODE_ENDPOINT" ]; then
      endpoints["$SUB_NODE_ENDPOINT"]=1
      [ -z "$SUB_NODE_NAME" ] || name_endpoints["$SUB_NODE_NAME"]="$SUB_NODE_ENDPOINT"
    fi
  done <"$2"
  [ "${#local_lines[@]}" -gt 0 ] || return 1
  current_block=""
  local pending_separator=0
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    if [ -z "$line" ]; then
      [ -z "$current_block" ] || pending_separator=1
      continue
    fi
    if [ "$pending_separator" = 1 ] && [ -n "$current_block" ]; then
      remote_blocks+=("$current_block"); current_block=""; has_blocks=1; pending_separator=0
    fi
    if [ -n "$current_block" ]; then current_block+=$'\n'"$line"; else current_block="$line"; fi
  done <"$1"
  [ -z "$current_block" ] || remote_blocks+=("$current_block")
  if [ "$has_blocks" = 1 ]; then
    for block in "${remote_blocks[@]}"; do
      local is_local=0
      while IFS= read -r line; do
        [ -n "$line" ] || continue
        if sub_line_is_local "$line"; then is_local=1; break; fi
      done <<<"$block"
      if [ "$is_local" = 0 ]; then kept_blocks+=("$block"); fi
    done
  else
    # 兼容旧版本无空行的扁平内容：逐行识别本机旧行；保留他机行并按 IP/host/endpoint 分组插入空行。
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line%$'\r'}"; [ -n "$line" ] || continue
      if sub_line_is_local "$line"; then continue; fi
      if [ -n "${seen_remote[$line]:-}" ]; then
        # 保留旧行为中的重复他机行，重复行仍跟随当前块。
        :
      fi
      seen_remote["$line"]=1
      cur_key="$(sub_node_group_key "$line")"
      if [ -z "$cur_block" ]; then
        cur_block="$line"; prev_key="$cur_key"
      elif [ "$cur_key" = "$prev_key" ]; then
        cur_block+=$'\n'"$line"
      else
        kept_blocks+=("$cur_block"); cur_block="$line"; prev_key="$cur_key"
      fi
    done <"$1"
    [ -z "$cur_block" ] || kept_blocks+=("$cur_block")
  fi
  local_block="$(printf '%s\n' "${local_lines[@]}")"
  local_block="${local_block%$'\n'}"
  for block in "${kept_blocks[@]}"; do
    [ -n "$block" ] || continue
    if [ "$first" = 1 ]; then printf '%s\n' "$block"; first=0
    else printf '\n%s\n' "$block"; fi
  done
  if [ "$first" = 1 ]; then printf '%s\n' "$local_block"
  else printf '\n%s\n' "$local_block"; fi
}

# 每次 HTTP 尝试上限 1..600 秒，连接上限 1..120 秒；拒绝小数/符号/前导零和溢出。
# GET 保留两次重试；整个上报可包含多次读取，不以此作为任务总时限。
sub_load_http_timeouts() {
  local key value limit default
  for key in sub_request_timeout sub_connect_timeout; do
    if [ "$key" = sub_request_timeout ]; then limit=600; default=120
    else limit=120; default=20; fi
    # manager 的 env_var 会修剪输入，先严格校验显式原始环境值。
    value="${!key:-}"
    if [ -n "$value" ] && ! [[ "$value" =~ ^[1-9][0-9]{0,2}$ ]]; then
      print_err "$key 必须是 1..$limit 的整数秒。"; return 1
    fi
    value="$(manager_env_or_setting "$key" '' && printf '.')" || return 1
    value="${value%.}"
    if [ -n "$value" ]; then
      if ! [[ "$value" =~ ^[1-9][0-9]{0,2}$ ]] || [ "$value" -gt "$limit" ]; then
        print_err "$key 必须是 1..$limit 的整数秒。"; return 1
      fi
    fi
    if [ "$key" = sub_request_timeout ]; then
      SUB_REQUEST_TIMEOUT_EXPLICIT="$value"; SUB_REQUEST_TIMEOUT="${value:-$default}"
    else
      SUB_CONNECT_TIMEOUT_EXPLICIT="$value"; SUB_CONNECT_TIMEOUT="${value:-$default}"
    fi
  done
}
sub_http() {
  # 不自动重试写请求：无条件重复 PATCH 可能覆盖其他 VPS 的并发更新。
  local method="$1" url="$2" header="$3" response="$4"
  local -a args=(-sS --connect-timeout "${SUB_CONNECT_TIMEOUT:-20}" --max-time "${SUB_REQUEST_TIMEOUT:-120}" -o "$response" -w '%{http_code}' -H "@$header")
  if [ "$method" = GET ]; then args+=(--retry 2 --retry-delay 2)
  else args+=(-X "$method" --data-binary "@$5"); fi
  curl "${args[@]}" "$url" 2>/dev/null
}
# curl 28 仅回读完整结果以确认提交；不重发 POST/PATCH，其他传输错误仍失败。
sub_http_write() {
  local method="$1" url="$2" read_url="$3" header="$4" response="$5" payload="$6" merged="$7" name="$8"
  local status rc=0 attempt
  status="$(sub_http "$method" "$url" "$header" "$response" "$payload")" || rc=$?
  if [ "$rc" = 28 ]; then
    for attempt in 1 2; do
      status="$(sub_http GET "$read_url" "$header" "$response")" || status=000
      if [ "$status" = 200 ] && sub_verify_remote "$response" "$merged" "$name"; then
        printf '200'; return 0
      fi
    done
    return 28
  fi
  [ "$rc" = 0 ] || return "$rc"
  printf '%s' "$status"
}
sub_write_payload() {
  jq -n --arg name "$1" --rawfile content "$2" '{name:$name,source:"local",content:$content}' >"$3"
}
# POST 撞键后重新读取、严格解析、重新合并；绝不 PATCH 旧 merged。
sub_dedup_retry() {
  local name="$1" header="$2" response="$3" merged="$4" local_file="$5" previous="$6" remote="$7" payload="$8"
  local base status
  base="$(substore_base)" || return 1
  status="$(sub_http GET "$base/api/sub/$(url_encode "$name")" "$header" "$response")" || return 1
  [ "$status" = 200 ] && sub_remote_content "$response" "$name" >"$remote" || return 1
  sub_merge_lines "$remote" "$local_file" "$previous" >"$merged" || return 1
  sub_write_payload "$name" "$merged" "$payload" || return 1
  status="$(sub_http_write PATCH "$base/api/sub/$(url_encode "$name")" "$base/api/sub/$(url_encode "$name")" "$header" "$response" "$payload" "$merged" "$name")" || return 1
  [ "$status" = 200 ] && sub_remote_content "$response" "$name" >/dev/null || return 1
  printf '%s' "$status"
}
# 归组（可选）：把本机订阅名追加进组合订阅，保留既有成员及其他字段。
sub_collection_data() {
  jq -ers --arg name "$2" '
    if length != 1 then error("multiple JSON values") else .[0] end
    | if type != "object" then error("not object") else . end
    | if has("status") then
        if .status == "success" and (has("error") | not) and (.data | type) == "object" then .data
        else error("unsuccessful envelope") end
      elif has("data") or has("error") then error("ambiguous object") else . end
    | if (.name | type) != "string" or .name != $name then error("wrong collection") else . end
    | if has("subscriptions") and (.subscriptions | type) != "array" then error("bad subscriptions") else . end
  ' "$1" 2>/dev/null
}
sub_collection_upsert() {
  local name="$1" header="$2" work="$3" collection base url status reread
  collection="$(substore_collection)"
  [ -n "$collection" ] || return 0
  case "$collection" in */*|*$'\n'*|*$'\r'*)
    print_warn 'Sub-Store 组合订阅名不能包含 / 或换行，已跳过归组。'; return 1 ;;
  esac
  base="$(substore_base)" || return 1
  url="$base/api/collection/$(url_encode "$collection")"
  status="$(sub_http GET "$url" "$header" "$work/coll-response")" || status=000
  if [ "$status" = 200 ]; then
    sub_collection_data "$work/coll-response" "$collection" >"$work/coll-data" || {
      print_warn 'Sub-Store 组合订阅响应格式非法，已跳过归组。'; return 1;
    }
    if jq -e --arg name "$name" 'def entry_name: if type == "string" then . elif type == "object" and (.name | type) == "string" then .name else "" end; (.subscriptions // []) | any(.[]; entry_name == $name)' "$work/coll-data" >/dev/null 2>&1; then
      return 0
    fi
    jq --arg name "$collection" --arg sub "$name" '{name:$name, subscriptions: ((.subscriptions // []) + [$sub])}' "$work/coll-data" >"$work/coll-payload" || return 1
    status="$(sub_http PATCH "$url" "$header" "$work/coll-response" "$work/coll-payload")" || status=000
  elif [ "$status" = 404 ] && { sub_response_error "$work/coll-response" RESOURCE_NOT_FOUND || sub_response_error "$work/coll-response" SUBSCRIPTION_NOT_FOUND; }; then
    jq -n --arg name "$collection" --arg sub "$name" '{name:$name, subscriptions:[$sub]}' >"$work/coll-payload" || return 1
    status="$(sub_http POST "$base/api/collections" "$header" "$work/coll-response" "$work/coll-payload")" || status=000
    if [ "$status" = 400 ] && sub_response_error "$work/coll-response" DUPLICATE_KEY; then
      reread="$(sub_http GET "$url" "$header" "$work/coll-response")" || reread=000
      status="$reread"
      if [ "$reread" = 200 ] && sub_collection_data "$work/coll-response" "$collection" >"$work/coll-data"; then
        jq --arg name "$collection" --arg sub "$name" '{name:$name, subscriptions: ((.subscriptions // []) + [$sub])}' "$work/coll-data" >"$work/coll-payload" || return 1
        status="$(sub_http PATCH "$url" "$header" "$work/coll-response" "$work/coll-payload")" || status=000
      else
        status=000
      fi
    fi
  else
    print_warn "读取组合订阅失败（HTTP $status），已跳过归组。"; return 1
  fi
  if [ "$status" != 200 ] && [ "$status" != 201 ]; then
    print_warn "写入组合订阅失败（HTTP $status），已跳过归组。"; return 1
  fi
  return 0
}

# 子 shell 隔离清理 trap；失败不得写成功状态/hash。
sub_report_substore_upload() (
  local name="$1" shared="$2" base token file work status method hash url attempt verified=0
  base="$(substore_base)" || { print_err 'Sub-Store 缺少后端地址。'; return 1; }
  command_exists curl && command_exists jq || { print_err 'Sub-Store 上报需要 curl 和 jq。'; return 1; }
  sub_load_http_timeouts || return 1
  file="$(substore_links_file)"
  [ -s "$file" ] || { print_err '节点链接文件不存在或为空。'; return 1; }
  work="$(mktemp -d "$(sub_dir)/.report.XXXXXX")" || return 1
  trap 'rm -rf -- "$work"' EXIT
  umask 077
  cp -- "$file" "$work/local" || return 1
  token="$(substore_token)"
  {
    printf 'Content-Type: application/json\n'
    if [ -n "$token" ]; then printf 'Authorization: Bearer %s\n' "$token"; fi
  } >"$work/header"
  status="$(sub_http GET "$base/api/sub/$(url_encode "$name")" "$work/header" "$work/response")" || status=000
  method=PATCH
  if [ "$status" = 200 ]; then
    sub_remote_content "$work/response" "$name" >"$work/remote" || {
      print_err '远端订阅 schema 非法或非 local，放弃写入以保护其他节点。'; return 1;
    }
  elif [ "$status" = 404 ] && {
    sub_response_error "$work/response" SUBSCRIPTION_NOT_FOUND || sub_response_error "$work/response" RESOURCE_NOT_FOUND;
  }; then
    method=POST; : >"$work/remote"
  elif [ "$status" = 500 ] || [ "$status" = 502 ] || [ "$status" = 503 ] || [ "$status" = 504 ]; then
    # Sub-Store 某些版本在订阅缺失时会抛 500（getSubscription 自身 delete bug），
    # 单靠错误码无法区分“不存在”和“读取失败”。用 GET /api/subs 列表二次判定：
    # 明确不存在 → POST 新建；明确存在 → 从列表取 content 作为合并基线；不可判定 → 放弃写入。
    local list_status list_rc=2
    list_status="$(sub_http GET "$base/api/subs" "$work/header" "$work/list")" || list_status=000
    if [ "$list_status" = 200 ]; then
      sub_subscription_exists "$work/list" "$name" && list_rc=0 || list_rc=$?
      if [ "$list_rc" = 0 ]; then
        if ! sub_sub_from_list "$work/list" "$name" "$work/listsub" ||
           ! sub_remote_content "$work/listsub" "$name" >"$work/remote"; then
          print_err '订阅已存在但列表内容不可用，放弃写入以保护其他节点。'; return 1
        fi
        print_warn "单订阅读取失败（HTTP $status），已从订阅列表获取合并基线。"
      elif [ "$list_rc" = 1 ]; then
        method=POST; : >"$work/remote"
        print_warn "单订阅读取失败（HTTP $status），列表确认不存在，改为新建。"
      else
        print_err "读取远端订阅失败（HTTP $status，列表不可判定），放弃写入。"; return 1
      fi
    else
      print_err "读取远端订阅失败（HTTP $status，列表 HTTP $list_status），放弃写入。"; return 1
    fi
  fi
  sub_merge_lines "$work/remote" "$work/local" "$(substore_last_uploaded_file)" >"$work/merged" || {
    print_err '合并订阅失败，放弃写入。'; return 1;
  }
  sub_write_payload "$name" "$work/merged" "$work/payload" || return 1
  url="$base/api/sub/$(url_encode "$name")"
  [ "$method" != POST ] || url="$base/api/subs"
  status="$(sub_http_write "$method" "$url" "$base/api/sub/$(url_encode "$name")" "$work/header" "$work/response" "$work/payload" "$work/merged" "$name")" || status=000
  if [ "$status" != 000 ] && [ "$method" = POST ] && sub_response_error "$work/response" DUPLICATE_KEY; then
    print_warn '订阅已存在，重新读取并合并后 PATCH。'
    status="$(sub_dedup_retry "$name" "$work/header" "$work/response" "$work/merged" \
      "$work/local" "$(substore_last_uploaded_file)" "$work/remote" "$work/payload")" || {
      print_err '重复创建后的重读/合并/更新失败。'; return 1;
    }
  fi
  if { [ "$status" != 200 ] && [ "$status" != 201 ]; } ||
      ! sub_remote_content "$work/response" "$name" >/dev/null; then
    print_err "Sub-Store 写入失败（HTTP $status 或响应 schema 错误）。"; return 1
  fi
  for attempt in 1 2 3; do
    # 带 no-cache 头绕过面板/CDN 的 GET 缓存，读到 PATCH 后的最新内容
    printf "Cache-Control: no-cache\nPragma: no-cache\n" >"$work/verify-header"
    cat "$work/header" >>"$work/verify-header"
    status="$(sub_http GET "$base/api/sub/$(url_encode "$name")" "$work/verify-header" "$work/response")" || status=000
    if [ "$status" = 200 ] && sub_verify_remote "$work/response" "$work/merged" "$name"; then
      verified=1; break
    fi
    if [ "$attempt" -lt 3 ]; then sleep 1; fi
  done
  if [ "$verified" != 1 ]; then
    # 保留最后一份「期望内容 / 远端实际响应」供排查（仅本机、权限 600）
    cp -- "$work/merged" "$(sub_dir)/verify-expected.txt" 2>/dev/null || true
    cp -- "$work/response" "$(sub_dir)/verify-actual.json" 2>/dev/null || true
    chmod 600 "$(sub_dir)/verify-expected.txt" "$(sub_dir)/verify-actual.json" 2>/dev/null || true
    print_err "完整合并结果校验失败（最后一次 GET HTTP ${status:-000}；可能并发冲突或 CDN 缓存）；未记录成功或 hash，请重试。差异摘要见上方日志，期望/实际内容已保存到 sub/verify-expected.txt 与 sub/verify-actual.json。"
    return 1
  fi
  if [ -n "$(substore_collection)" ]; then
    sub_collection_upsert "$name" "$work/header" "$work" || print_warn '节点已上报，但组合订阅归组失败（可在 Sub-Store 手动添加）。'
  fi
  hash="$(sub_content_hash "$work/local")" || return 1
  [ -n "$hash" ] || return 1
  url="$base/download/$(url_encode "$name")?target=$(url_encode "$(substore_target)")"
  cp -- "$work/local" "$(substore_last_uploaded_file)" || return 1
  chmod 600 "$(substore_last_uploaded_file)" || return 1
  printf '%s\n' "$url" >"$(sub_url_file)" || return 1
  chmod 600 "$(sub_url_file)" || return 1
  set_setting sub_url "$url" && set_setting sub_hash "$hash" && set_setting sub_links_hash "$hash" || return 1
  if [ "$shared" = 1 ]; then set_setting sub_shared 1 || return 1
  else set_setting sub_machine "$name" || return 1; fi
  [ -z "$SUB_REQUEST_TIMEOUT_EXPLICIT" ] || set_setting sub_request_timeout "$SUB_REQUEST_TIMEOUT_EXPLICIT" || return 1
  [ -z "$SUB_CONNECT_TIMEOUT_EXPLICIT" ] || set_setting sub_connect_timeout "$SUB_CONNECT_TIMEOUT_EXPLICIT" || return 1
  print_ok "节点已上报 Sub-Store（完整合并校验通过）：$url"
)
sub_report_substore_shared() { sub_report_substore_upload "$(substore_shared_name)" 1; }
sub_report_substore() {
  sub_report_lock_acquire || return 1
  local rc=0
  if [ "$(manager_env_or_setting sub_shared '')" = 1 ]; then sub_report_substore_shared || rc=$?
  else sub_report_substore_upload "$(sub_machine)" 0 || rc=$?; fi
  sub_report_lock_release
  return "$rc"
}
